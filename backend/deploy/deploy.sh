#!/usr/bin/env bash
# Builds rpi-netmgr-server on this machine and deploys it to a Raspberry Pi.
#
# Usage:
#   backend/deploy/deploy.sh <user>@<host>              build, upload, install
#   backend/deploy/deploy.sh <user>@<host> --rollback   switch to previous release
#
# Environment (optional):
#   RPI_NETMGR_PORT   HTTP port used for the health check (default 8080)
#
# Exit codes:
#   0  deployed (or rolled back) and the health check passed
#   1  unexpected error
#   2  usage error / invalid user or host
#   3  one-time bootstrap needed: run the printed `ssh -t ... sudo ...` command
#   4  preflight failed (Docker not running, SSH key auth, not aarch64/systemd)
#   5  build failed
#   6  upload failed
#   7  install/rollback on the Pi failed (the helper printed the journal)
#   8  health check failed
#
# Must stay compatible with macOS's /bin/bash 3.2.
set -euo pipefail

readonly STAGING_NAME="rpi-netmgr-staging"
readonly HELPER="/usr/local/sbin/rpi-netmgr-install"
readonly SERVICE_NAME="rpi-netmgr"
readonly HEALTH_ATTEMPTS=20

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
backend_dir="$(cd "${script_dir}/.." && pwd)"
readonly script_dir backend_dir

say() { printf 'deploy: %s\n' "$*" >&2; }
fail() {
    local code="$1"
    shift
    printf 'deploy: ERROR: %s\n' "$*" >&2
    exit "${code}"
}
usage() {
    printf 'usage: %s <user>@<host> [--rollback]\n' "$(basename "$0")" >&2
    exit 2
}

# --- arguments ----------------------------------------------------------------

[[ $# -ge 1 && $# -le 2 ]] || usage
target="$1"
mode="deploy"
if [[ $# -eq 2 ]]; then
    [[ "$2" == "--rollback" ]] || usage
    mode="rollback"
fi

[[ "${target}" == *@* ]] || usage
user="${target%%@*}"
host="${target#*@}"

# User: POSIX-ish login name. Host: DNS name or IPv4 (letters, digits, dots,
# hyphens; must not start with '-' so ssh can't read it as an option).
[[ "${user}" =~ ^[a-z_][a-z0-9_-]*$ && ${#user} -le 32 ]] \
    || fail 2 "invalid user '${user}' (expected ^[a-z_][a-z0-9_-]*\$)"
[[ "${host}" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ && ${#host} -le 253 ]] \
    || fail 2 "invalid host '${host}' (hostname or IPv4 address only)"

port="${RPI_NETMGR_PORT:-8080}"
[[ "${port}" =~ ^[0-9]{1,5}$ && "${port}" -ge 1 && "${port}" -le 65535 ]] \
    || fail 2 "invalid RPI_NETMGR_PORT '${port}'"

readonly user host port mode
readonly dest="${user}@${host}"
readonly bootstrap_cmd="ssh -t ${dest} 'sudo bash ~/${STAGING_NAME}/pi-bootstrap.sh'"

# Remote commands are built only from the readonly constants above (fixed
# paths/names). No user input is ever interpolated into them; user/host only
# appear as the validated ssh/scp destination argument.
#
# One SSH connection is reused for all ssh/scp calls (ControlMaster). The
# control socket lives in a private 0700 dir under /tmp, not $TMPDIR: macOS
# limits Unix socket paths to ~104 bytes and $TMPDIR is long there.
ctl_dir=""
upload_tmp=""
ssh_opts=(-o BatchMode=yes -o ConnectTimeout=10)

cleanup() {
    if [[ -n "${ctl_dir}" ]]; then
        ssh -o "ControlPath=${ctl_dir}/%C" -O exit -- "${dest}" >/dev/null 2>&1 || true
        rm -rf -- "${ctl_dir}"
    fi
    if [[ -n "${upload_tmp}" ]]; then
        rm -rf -- "${upload_tmp}"
    fi
}

setup_ssh() {
    ctl_dir="$(mktemp -d /tmp/rpinm-ssh.XXXXXX)" || fail 1 "mktemp failed"
    chmod 0700 "${ctl_dir}"
    ssh_opts=(-o BatchMode=yes -o ConnectTimeout=10
        -o ControlMaster=auto -o "ControlPath=${ctl_dir}/%C" -o ControlPersist=60)
}

remote() {
    ssh "${ssh_opts[@]}" -- "${dest}" "$1"
}

# --- steps --------------------------------------------------------------------

preflight() {
    if [[ "${mode}" == deploy ]]; then
        command -v docker >/dev/null 2>&1 || fail 4 "docker not found. Install Docker Desktop."
        docker info >/dev/null 2>&1 \
            || fail 4 "the Docker daemon is not running. Start Docker Desktop (open -a Docker), wait until it is up, then retry."
    fi
    command -v curl >/dev/null 2>&1 || fail 4 "curl not found"

    # The first remote call opens the shared connection and doubles as the
    # SSH login check.
    local info arch init
    if ! info="$(remote 'uname -m; if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then echo systemd; else echo no-systemd; fi')"; then
        say "cannot reach ${dest} or log in with an SSH key (BatchMode)."
        say "Check the host is up and on the network (ping ${host}). If it is, fix key login once, in your own terminal:"
        say "  ssh ${dest}          # accept the host key, check the password works"
        say "  ssh-copy-id ${dest}  # install your public key (create one with ssh-keygen -t ed25519 if needed)"
        exit 4
    fi
    arch="$(printf '%s\n' "${info}" | sed -n 1p)"
    init="$(printf '%s\n' "${info}" | sed -n 2p)"
    [[ "${arch}" == aarch64 ]] || fail 4 "remote is '${arch}', expected aarch64 (64-bit Raspberry Pi OS / Debian)"
    [[ "${init}" == systemd ]] || fail 4 "remote is not running systemd"
    say "preflight OK (${dest}: aarch64, systemd)"
}

build() {
    say "building linux/arm64 binary in Docker..."
    "${script_dir}/build-arm64.sh" >/dev/null || fail 5 "build failed"
}

upload() {
    local bin="${backend_dir}/target/linux-arm64/release/rpi-netmgr-server"
    [[ -f "${bin}" ]] || fail 5 "missing ${bin}"

    upload_tmp="$(mktemp -d "${TMPDIR:-/tmp}/rpi-netmgr-deploy.XXXXXX")" || fail 6 "mktemp failed"
    local tmp="${upload_tmp}"
    cp -- "${bin}" "${tmp}/rpi-netmgr-server"
    cp -- "${script_dir}/rpi-netmgr.service" "${tmp}/rpi-netmgr.service"
    cp -- "${script_dir}/pi-install.sh" "${tmp}/pi-install.sh"
    cp -- "${script_dir}/pi-bootstrap.sh" "${tmp}/pi-bootstrap.sh"
    (
        cd "${tmp}"
        shasum -a 256 rpi-netmgr-server rpi-netmgr.service pi-install.sh pi-bootstrap.sh >SHA256SUMS
    )

    say "uploading to ${dest}:~/${STAGING_NAME}/ ..."
    remote "mkdir -p ${STAGING_NAME} && chmod 0700 ${STAGING_NAME}" || fail 6 "could not create staging dir"
    scp -q "${ssh_opts[@]}" -- \
        "${tmp}/rpi-netmgr-server" "${tmp}/rpi-netmgr.service" \
        "${tmp}/pi-install.sh" "${tmp}/pi-bootstrap.sh" "${tmp}/SHA256SUMS" \
        "${dest}:${STAGING_NAME}/" || fail 6 "scp failed"
}

# Exits 3 unless the helper is installed, callable via `sudo -n`, and (for a
# deploy) identical to the local pi-install.sh (version and SHA-256).
check_helper() {
    local out remote_ver remote_sum
    out="$(remote "v=\$(sudo -n ${HELPER} --version 2>/dev/null) || v=missing; s=\$(sha256sum ${HELPER} 2>/dev/null | cut -d' ' -f1); echo \"\$v \${s:-missing}\"")" \
        || fail 4 "could not query the helper on ${dest}"
    remote_ver="${out%% *}"
    remote_sum="${out##* }"

    if [[ "${remote_ver}" == missing ]]; then
        need_bootstrap "the install helper or its sudoers rule is not set up on ${dest}"
    fi
    [[ "${mode}" == rollback ]] && return 0

    local local_ver local_sum
    local_ver="$(sed -n 's/^readonly HELPER_VERSION="\(.*\)"$/\1/p' "${script_dir}/pi-install.sh")"
    local_sum="$(shasum -a 256 "${script_dir}/pi-install.sh" | cut -d' ' -f1)"
    if [[ "${remote_ver}" != "${local_ver}" || "${remote_sum}" != "${local_sum}" ]]; then
        need_bootstrap "the helper on ${dest} (version ${remote_ver}) differs from the local one (version ${local_ver})"
    fi
}

need_bootstrap() {
    say "$1."
    if [[ "${mode}" == rollback ]]; then
        say "Rollback needs the helper. Run a normal deploy first."
    else
        say "One-time bootstrap needed. Run this in your own terminal (it asks for your sudo password):"
        printf '\n    %s\n\n' "${bootstrap_cmd}" >&2
        say "It installs the helper and sudoers rule, then performs this deploy. Re-run deploy.sh afterwards to verify."
    fi
    exit 3
}

run_helper() {
    if [[ "${mode}" == rollback ]]; then
        say "rolling back on ${dest}..."
        remote "sudo -n ${HELPER} --rollback" || fail 7 "rollback failed on ${dest}"
    else
        say "installing on ${dest}..."
        # Passes the helper output through, including a one-time BLE_PIN line.
        remote "sudo -n ${HELPER}" || fail 7 "install failed on ${dest} (see the helper output above; if activation failed, it restored the previous release)"
    fi
}

health_check() {
    local url="http://${host}:${port}/api/v1/health" body="" i
    say "health check ${url}"
    for ((i = 1; i <= HEALTH_ATTEMPTS; i++)); do
        if body="$(curl -fsS --max-time 2 "${url}" 2>/dev/null)" \
            && grep -Eq '"name"[[:space:]]*:[[:space:]]*"rpi-netmgr"' <<<"${body}"; then
            say "healthy: ${body}"
            return 0
        fi
        sleep 1
    done
    say "health check failed after ${HEALTH_ATTEMPTS} attempts (last body: ${body:-none})"
    say "journal (needs the SSH user in the adm or systemd-journal group):"
    remote "journalctl -u ${SERVICE_NAME} -n 50 --no-pager" >&2 || true
    exit 8
}

main() {
    trap cleanup EXIT
    setup_ssh
    preflight
    if [[ "${mode}" == deploy ]]; then
        build
        upload
    fi
    check_helper
    run_helper
    health_check
    say "done. Destination: /opt/rpi-netmgr/current -> releases/<UTC timestamp>"
}

main
