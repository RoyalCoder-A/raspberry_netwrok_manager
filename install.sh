#!/usr/bin/env bash
# Raspberry Pi Network Manager (rpi-netmgr) installer.
#
# Installs, updates or uninstalls the rpi-netmgr backend on a Raspberry Pi
# running a 64-bit Debian or Raspberry Pi OS with NetworkManager. Releases are
# downloaded from the GitHub releases of the fixed repository below, over
# HTTPS, and verified with the release's SHA256SUMS.
#
#   curl -fsSL https://raw.githubusercontent.com/RoyalCoder-A/raspberry_netwrok_manager/main/install.sh | sudo bash
#   curl -fsSL .../install.sh | sudo bash -s -- --update
#   curl -fsSL .../install.sh | sudo bash -s -- --version v1.0.0
#   curl -fsSL .../install.sh | sudo bash -s -- --uninstall --yes
#
# The layout is the same as backend/deploy/pi-install.sh (used by deploy.sh),
# so both can manage the same Pi:
#   /opt/rpi-netmgr/releases/<UTC timestamp>/  rpi-netmgr-server, rpi-netmgr.service, VERSION
#   /opt/rpi-netmgr/current                    symlink to the active release
#   /etc/systemd/system/rpi-netmgr.service     unit (copied from the release)
#   /etc/rpi-netmgr.env                        root 0600, created once with a random BLE_PIN
#   /var/lib/rpi-netmgr                        service state (StateDirectory)
#
# Exit codes: 0 success (or already up to date), 1 error, 2 usage error or
# uninstall not confirmed, 3 uninstall finished with errors (every step still
# ran; the summary lists the failed ones).
#
# Everything runs inside main(), called on the last line, so a truncated
# download can never run half a script.
set -euo pipefail
umask 022
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export LC_ALL=C

readonly GH_OWNER=RoyalCoder-A
readonly GH_REPO=raspberry_netwrok_manager
readonly GH_REPO_URL="https://github.com/${GH_OWNER}/${GH_REPO}"
readonly GH_DOWNLOAD_URL="${GH_REPO_URL}/releases/download"
readonly GH_LATEST_API="https://api.github.com/repos/${GH_OWNER}/${GH_REPO}/releases/latest"
readonly TAG_RE='^v[0-9]+\.[0-9]+\.[0-9]+$'

readonly BASE_DIR=/opt/rpi-netmgr
readonly RELEASES_DIR=/opt/rpi-netmgr/releases
readonly CURRENT_LINK=/opt/rpi-netmgr/current
readonly UNIT_NAME=rpi-netmgr.service
readonly UNIT_DEST=/etc/systemd/system/rpi-netmgr.service
readonly ENV_FILE=/etc/rpi-netmgr.env
readonly STATE_DIR=/var/lib/rpi-netmgr
# Shared with pi-install.sh, so the installer and the deploy helper never run
# at the same time.
readonly LOCK_DIR=/run/rpi-netmgr
readonly BIN_NAME=rpi-netmgr-server
readonly VERSION_NAME=VERSION
readonly SUMS_NAME=SHA256SUMS
readonly EXPECTED_EXEC="ExecStart=${CURRENT_LINK}/${BIN_NAME}"
readonly KEEP_RELEASES=3
# A start counts as healthy once the unit has been `active` for
# STABLE_SECONDS consecutive checks, within START_TIMEOUT seconds, and then
# GET /api/v1/health reports the expected version within HEALTH_ATTEMPTS tries.
readonly STABLE_SECONDS=5
readonly START_TIMEOUT=25
readonly HEALTH_ATTEMPTS=20
readonly DEFAULT_PORT=8080
readonly RELEASE_RE='^[0-9]{8}T[0-9]{6}Z(-[0-9]+)?$'
readonly PACKAGES=(network-manager openvpn nftables iproute2 procps bluez curl ca-certificates)

# Uninstall only (the deploy.sh helper, its sudoers rule and config).
readonly HELPER_PATH=/usr/local/sbin/rpi-netmgr-install
readonly SUDOERS_FILE=/etc/sudoers.d/rpi-netmgr
readonly DEPLOY_CONF=/etc/rpi-netmgr-deploy.conf
readonly STAGING_NAME=rpi-netmgr-staging
# Upper bound for `rpi-netmgr-server reset --all` (RuntimeMaxSec of its
# transient unit; the binary stops itself after 170 s).
readonly RESET_TIMEOUT=180
readonly RESET_UNIT=rpi-netmgr-uninstall-reset.service
# Printed by binaries that have the `reset --all` mode (USAGE in
# crates/server/src/main.rs). Keep in sync with pi-install.sh.
readonly RESET_USAGE='usage: rpi-netmgr-server [reset --all]'
readonly UNINSTALL_FAILED_EXIT=3

# Set while a release dir exists that isn't active yet; cleanup() removes it
# if the script stops before it became `current`.
NEW_RELEASE=""
WORK_DIR=""
# The BLE PIN, only if this run created ENV_FILE.
NEW_PIN=""

# `|| true`: the SSH session may drop (stdout becomes a broken pipe); logging
# must never abort the remaining steps.
log() { printf 'rpi-netmgr: %s\n' "$*" || true; }
die() {
    printf 'rpi-netmgr: ERROR: %s\n' "$*" >&2 || true
    exit 1
}
usage_error() {
    printf 'rpi-netmgr: %s\n' "$*" >&2
    printf "Run with --help for usage.\n" >&2
    exit 2
}

show_help() {
    cat <<EOF
Raspberry Pi Network Manager installer

Usage (as root):
  install.sh                      install the latest release (or update to it)
  install.sh --update             update an existing install to the latest release
  install.sh --version vX.Y.Z     install that release (also for --update; downgrades allowed)
  install.sh --uninstall [--yes]  reset everything the app changed, then remove it
  install.sh --help               show this help

One-liner:
  curl -fsSL https://raw.githubusercontent.com/${GH_OWNER}/${GH_REPO}/main/install.sh | sudo bash -s -- [options]

Requirements: Debian or Raspberry Pi OS 64-bit (arm64), systemd, apt-get and an
active NetworkManager. Installs only missing packages from:
  ${PACKAGES[*]}

--uninstall asks for confirmation on the terminal; pass --yes when there is
none. Packages and the Wi-Fi connection in use are kept.

Exit codes: 0 ok, 1 error, 2 usage error or uninstall not confirmed,
3 uninstall finished with errors.
EOF
}

cleanup() {
    local st=$?
    if [[ -n "${NEW_RELEASE}" && "${NEW_RELEASE}" =~ ${RELEASE_RE} && -d "${RELEASES_DIR}/${NEW_RELEASE}" ]] \
        && [[ "$(current_release)" != "${NEW_RELEASE}" ]]; then
        rm -rf -- "${RELEASES_DIR:?}/${NEW_RELEASE}" || true
    fi
    if [[ -n "${WORK_DIR}" && -d "${WORK_DIR}" ]]; then
        rm -rf -- "${WORK_DIR}" || true
    fi
    return "${st}"
}

# --- checks -------------------------------------------------------------------

require_root() {
    [[ "${EUID}" -eq 0 ]] || die "must run as root (use sudo)"
}

require_systemd() {
    if [[ ! -d /run/systemd/system ]] || ! command -v systemctl >/dev/null 2>&1; then
        die "systemd is required (systemctl not found or systemd is not PID 1)"
    fi
}

require_platform() {
    local arch dpkg_arch
    arch="$(uname -m)"
    [[ "${arch}" == aarch64 ]] || die "a 64-bit ARM system (aarch64) is required, found ${arch}"
    if ! command -v apt-get >/dev/null 2>&1 || ! command -v dpkg >/dev/null 2>&1; then
        die "apt-get is required (Debian or Raspberry Pi OS)"
    fi
    # A 64-bit kernel can run a 32-bit userland (armhf); the binary needs arm64.
    dpkg_arch="$(dpkg --print-architecture)"
    [[ "${dpkg_arch}" == arm64 ]] \
        || die "a 64-bit OS is required (dpkg architecture is ${dpkg_arch}, need arm64); install Raspberry Pi OS (64-bit)"
}

# Only checks; never installs, enables or starts anything network-related.
require_network_manager() {
    if ! systemctl is-active --quiet NetworkManager.service; then
        cat >&2 <<'EOF'
rpi-netmgr: ERROR: NetworkManager is not active.
  rpi-netmgr manages Wi-Fi through NetworkManager. This installer never switches
  the network stack itself, because that could cut off your SSH session.
  Raspberry Pi OS Bookworm (12) and later use NetworkManager by default. On an
  older image, switch to NetworkManager yourself (e.g. raspi-config's network
  configuration option, with a keyboard and screen attached), check that
  `systemctl is-active NetworkManager` prints "active", then run this again.
EOF
        exit 1
    fi
}

# Takes an exclusive lock in a root-only directory (a lock in the
# world-writable /run/lock could be pre-created or held by any user).
take_lock() {
    [[ ! -L "${LOCK_DIR}" ]] || die "${LOCK_DIR} is a symlink"
    (umask 077 && mkdir -p "${LOCK_DIR}")
    [[ -d "${LOCK_DIR}" && ! -L "${LOCK_DIR}" ]] || die "${LOCK_DIR} is not a directory"
    [[ "$(stat -c %u "${LOCK_DIR}")" == 0 ]] || die "${LOCK_DIR} must be owned by root"
    chmod 0700 "${LOCK_DIR}"
    umask 077
    exec 9>"${LOCK_DIR}/install.lock"
    umask 022
    flock -n 9 || die "another rpi-netmgr install, update or uninstall is running"
}

# --- packages -----------------------------------------------------------------

package_installed() {
    [[ "$(dpkg-query -W -f='${Status}' "$1" 2>/dev/null || true)" == "install ok installed" ]]
}

# Installs only the missing packages (never upgrades the ones present, so a
# running NetworkManager isn't restarted under the SSH session).
ensure_packages() {
    local p
    local -a missing=()
    for p in "${PACKAGES[@]}"; do
        package_installed "${p}" || missing+=("${p}")
    done
    if (( ${#missing[@]} == 0 )); then
        log "all required packages are installed"
        return 0
    fi
    log "installing packages: ${missing[*]}"
    DEBIAN_FRONTEND=noninteractive apt-get update 9>&- || die "apt-get update failed"
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${missing[@]}" 9>&- \
        || die "apt-get install failed"
}

# --- download and verification ------------------------------------------------

# HTTPS only, also after redirects (release assets redirect to GitHub's CDN).
https_get() {
    local url="$1" out="$2"
    curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL \
        --retry 3 --connect-timeout 15 --max-time 600 \
        -o "${out}" "${url}" 9>&-
}

latest_tag() {
    local json="${WORK_DIR}/latest.json" tag
    https_get "${GH_LATEST_API}" "${json}" \
        || die "could not query the latest release (${GH_LATEST_API}); no release yet, or GitHub's rate limit was hit. Try --version vX.Y.Z"
    tag="$(grep -oE '"tag_name"[[:space:]]*:[[:space:]]*"[^"]*"' "${json}" \
        | sed -nE '1s/.*"([^"]*)"$/\1/p' || true)"
    [[ "${tag}" =~ ${TAG_RE} ]] || die "the latest release has no valid tag_name (vX.Y.Z)"
    printf '%s\n' "${tag}"
}

# Prints the expected SHA-256 for file name $2 from sums file $1 (exactly one
# entry, bare name, optionally in binary mode `*name`).
expected_sum() {
    local sums="$1" name="$2" result
    result="$(awk -v n="${name}" '
        ($2 == n || $2 == ("*" n)) && NF == 2 && length($1) == 64 && $1 ~ /^[0-9a-f]+$/ { print $1; c++ }
        END { if (c != 1) exit 1 }
    ' "${sums}")" || return 1
    printf '%s\n' "${result}"
}

# Checks file $2 (in WORK_DIR) against its single line in sums file $1.
verify_sum() {
    local sums="$1" name="$2" want
    want="$(expected_sum "${sums}" "${name}")" || die "${SUMS_NAME} has no unique entry for ${name}"
    printf '%s  %s\n' "${want}" "${name}" >"${WORK_DIR}/check.sha256"
    (cd "${WORK_DIR}" && sha256sum -c --strict --quiet check.sha256) \
        || die "checksum mismatch for ${name}"
}

# ELF magic, 64-bit, little-endian, ET_EXEC/ET_DYN, e_machine = EM_AARCH64 (183).
check_elf_aarch64() {
    local f="$1" hex
    hex="$(od -An -tx1 -N20 "${f}" | tr -d ' \n')"
    [[ "${#hex}" -eq 40 ]] || return 1
    [[ "${hex:0:8}" == 7f454c46 ]] || return 1  # \x7fELF
    [[ "${hex:8:2}" == 02 ]] || return 1        # ELFCLASS64
    [[ "${hex:10:2}" == 01 ]] || return 1       # ELFDATA2LSB
    [[ "${hex:32:4}" == 0200 || "${hex:32:4}" == 0300 ]] || return 1  # EXEC / DYN
    [[ "${hex:36:4}" == b700 ]] || return 1     # EM_AARCH64
}

# Downloads, verifies and extracts release $1 into WORK_DIR/x.
fetch_release() {
    local tag="$1" tarball="rpi-netmgr-$1-linux-arm64.tar.gz"
    local x="${WORK_DIR}/x" listing entry name v

    log "downloading ${tarball}"
    https_get "${GH_DOWNLOAD_URL}/${tag}/${SUMS_NAME}" "${WORK_DIR}/${SUMS_NAME}" \
        || die "could not download ${SUMS_NAME} of ${tag} (does release ${tag} exist?)"
    https_get "${GH_DOWNLOAD_URL}/${tag}/${tarball}" "${WORK_DIR}/${tarball}" \
        || die "could not download ${tarball}"
    verify_sum "${WORK_DIR}/${SUMS_NAME}" "${tarball}"
    log "checksum OK"

    # Only the three expected top-level files may be in the archive.
    listing="$(tar -tzf "${WORK_DIR}/${tarball}")" || die "${tarball} is not a valid archive"
    while IFS= read -r entry; do
        name="${entry#./}"
        case "${name}" in
            '' | "${BIN_NAME}" | "${UNIT_NAME}" | "${VERSION_NAME}") ;;
            *) die "unexpected entry in ${tarball}: $(printf '%q' "${entry}")" ;;
        esac
    done <<<"${listing}"
    mkdir -m 0700 "${x}"
    tar -xzf "${WORK_DIR}/${tarball}" -C "${x}" --no-same-owner --no-same-permissions \
        || die "could not extract ${tarball}"
    for name in "${BIN_NAME}" "${UNIT_NAME}" "${VERSION_NAME}"; do
        [[ -f "${x}/${name}" && ! -L "${x}/${name}" ]] || die "${tarball} has no regular file ${name}"
    done

    check_elf_aarch64 "${x}/${BIN_NAME}" || die "${BIN_NAME} is not an ELF aarch64 executable"
    grep -qxF "${EXPECTED_EXEC}" "${x}/${UNIT_NAME}" \
        || die "${UNIT_NAME} must contain '${EXPECTED_EXEC}'"
    v="$(sed -n '1{s/[[:space:]]//g;p;}' "${x}/${VERSION_NAME}")"
    [[ "${v}" == "${tag}" || "v${v}" == "${tag}" ]] \
        || die "${VERSION_NAME} in ${tarball} does not match ${tag}"
    log "binary type and unit OK"
}

# --- releases -----------------------------------------------------------------

# Release dir names, oldest first (names sort chronologically).
list_releases() {
    [[ -d "${RELEASES_DIR}" ]] || return 0
    local d name
    for d in "${RELEASES_DIR}"/*; do
        [[ -d "${d}" && ! -L "${d}" ]] || continue
        name="$(basename "${d}")"
        [[ "${name}" =~ ${RELEASE_RE} ]] && printf '%s\n' "${name}"
    done | sort
}

# Name of the release `current` points at, or empty.
current_release() {
    [[ -L "${CURRENT_LINK}" ]] || return 0
    local target name
    target="$(readlink "${CURRENT_LINK}")"
    name="$(basename "${target}")"
    if [[ "${target}" == "${RELEASES_DIR}/${name}" && "${name}" =~ ${RELEASE_RE} ]]; then
        printf '%s\n' "${name}"
    fi
}

# Tag recorded in release $1, or empty (e.g. a deploy.sh build has none).
release_version() {
    local f="${RELEASES_DIR}/$1/${VERSION_NAME}" v
    [[ -f "${f}" && ! -L "${f}" ]] || return 0
    v="$(sed -n '1{s/[[:space:]]//g;p;}' "${f}")"
    [[ "${v}" =~ ${TAG_RE} ]] && printf '%s\n' "${v}"
    return 0
}

# Newest release older than $1, or empty.
previous_release() {
    local cur="$1" r prev=""
    while IFS= read -r r; do
        [[ "${r}" < "${cur}" ]] && prev="${r}"
    done < <(list_releases)
    printf '%s\n' "${prev}"
}

new_release_name() {
    local base name n=0
    base="$(date -u +%Y%m%dT%H%M%SZ)"
    name="${base}"
    while [[ -e "${RELEASES_DIR}/${name}" ]]; do
        n=$((n + 1))
        name="${base}-${n}"
    done
    printf '%s\n' "${name}"
}

# Atomically points `current` at release $1.
# Note: functions called from an `if` condition run with `set -e` suspended,
# so everything on the activation path checks each step explicitly.
switch_current() {
    local name="$1" tmp="${BASE_DIR}/.current.tmp"
    if [[ ! "${name}" =~ ${RELEASE_RE} || ! -d "${RELEASES_DIR}/${name}" ]]; then
        log "bad release ${name}"
        return 1
    fi
    rm -f "${tmp}" || return 1
    ln -s "${RELEASES_DIR}/${name}" "${tmp}" || return 1
    mv -T "${tmp}" "${CURRENT_LINK}" || return 1
}

install_unit_from() {
    install -o root -g root -m 0644 "${RELEASES_DIR}/$1/${UNIT_NAME}" "${UNIT_DEST}" || return 1
}

# Keeps the newest KEEP_RELEASES releases plus `current` and its predecessor.
prune_releases() {
    local cur prev r
    cur="$(current_release)"
    prev=""
    [[ -n "${cur}" ]] && prev="$(previous_release "${cur}")"
    local -a all=()
    while IFS= read -r r; do all+=("${r}"); done < <(list_releases)
    local total=${#all[@]} i
    for ((i = 0; i < total - KEEP_RELEASES; i++)); do
        r="${all[i]}"
        [[ "${r}" == "${cur}" || "${r}" == "${prev}" ]] && continue
        [[ "${r}" =~ ${RELEASE_RE} ]] || continue
        log "pruning old release ${r}"
        rm -rf -- "${RELEASES_DIR:?}/${r}"
    done
}

# --- service ------------------------------------------------------------------

# Succeeds once the unit stays active for STABLE_SECONDS in a row.
wait_active() {
    local waited=0 stable=0
    while (( waited < START_TIMEOUT )); do
        if systemctl is-active --quiet "${UNIT_NAME}"; then
            stable=$((stable + 1))
            (( stable >= STABLE_SECONDS )) && return 0
        else
            stable=0
        fi
        sleep 1
        waited=$((waited + 1))
    done
    return 1
}

# `9>&-`: children must not inherit the lock fd.
restart_service() {
    systemctl daemon-reload 9>&- || { log "systemctl daemon-reload failed"; return 1; }
    systemctl enable --quiet "${UNIT_NAME}" 9>&- || { log "systemctl enable failed"; return 1; }
    systemctl restart "${UNIT_NAME}" 9>&- || true  # judged by wait_active
}

journal_tail() {
    log "last journal lines for ${UNIT_NAME}:"
    journalctl -u "${UNIT_NAME}" -n 50 --no-pager 9>&- || true
}

# Prints "<host> <port>" for the health check, from BIND_ADDR in ENV_FILE.
# The file is parsed line by line, never sourced; the last assignment wins
# (as in systemd). Anything unrecognized falls back to 127.0.0.1:8080.
health_target() {
    local line value="" host=127.0.0.1 port="${DEFAULT_PORT}"
    if [[ -f "${ENV_FILE}" && ! -L "${ENV_FILE}" ]]; then
        while IFS= read -r line || [[ -n "${line}" ]]; do
            line="${line#"${line%%[![:space:]]*}"}"
            [[ "${line}" == BIND_ADDR=* ]] || continue
            value="${line#BIND_ADDR=}"
        done <"${ENV_FILE}"
    fi
    value="${value%"${value##*[![:space:]]}"}"
    if [[ "${value}" =~ ^\"(.*)\"$ || "${value}" =~ ^\'(.*)\'$ ]]; then
        value="${BASH_REMATCH[1]}"
    fi
    if [[ "${value}" =~ ^([0-9]{1,3}(\.[0-9]{1,3}){3}):([0-9]{1,5})$ ]]; then
        [[ "${BASH_REMATCH[1]}" != 0.0.0.0 ]] && host="${BASH_REMATCH[1]}"
        port="${BASH_REMATCH[3]}"
    elif [[ "${value}" =~ ^\[([0-9A-Fa-f:]+)\]:([0-9]{1,5})$ ]]; then
        if [[ "${BASH_REMATCH[1]}" == :: ]]; then host='[::1]'; else host="[${BASH_REMATCH[1]}]"; fi
        port="${BASH_REMATCH[2]}"
    fi
    if ! [[ "${port}" =~ ^[0-9]+$ ]] || (( 10#${port} < 1 || 10#${port} > 65535 )); then
        host=127.0.0.1
        port="${DEFAULT_PORT}"
    fi
    printf '%s %s\n' "${host}" "$((10#${port}))"
}

# Succeeds once GET /api/v1/health reports name rpi-netmgr and version $1
# (without the leading v).
health_check() {
    local want="$1" host port url body="" i
    read -r host port < <(health_target)
    url="http://${host}:${port}/api/v1/health"
    log "health check ${url}"
    for ((i = 1; i <= HEALTH_ATTEMPTS; i++)); do
        if body="$(curl --noproxy '*' -fsS --max-time 2 "${url}" 2>/dev/null 9>&-)" \
            && grep -qF '"name":"rpi-netmgr"' <<<"${body}" \
            && grep -qF "\"version\":\"${want}\"" <<<"${body}"; then
            log "healthy: ${body}"
            return 0
        fi
        sleep 1
    done
    log "health check failed (expected version ${want}; last response: ${body:-none})"
    return 1
}

# --- env file -----------------------------------------------------------------

# Uniform random 8-digit PIN (rejection sampling avoids modulo bias).
random_pin() {
    local n
    while :; do
        n="$(od -An -N4 -tu4 /dev/urandom | tr -d ' \n')" || return 1
        [[ "${n}" =~ ^[0-9]+$ ]] || return 1
        (( n < 4200000000 )) && break
    done
    printf '%08d\n' "$(( n % 100000000 ))"
}

# Creates ENV_FILE (root 0600) with a fresh PIN if it doesn't exist. Never
# overwrites. The PIN is kept in NEW_PIN and printed once, in the summary.
ensure_env_file() {
    if [[ -e "${ENV_FILE}" || -L "${ENV_FILE}" ]]; then
        return 0
    fi
    local tmp pin
    tmp="$(umask 077 && mktemp /etc/.rpi-netmgr.env.XXXXXX)" || return 1
    pin="$(random_pin)" || { rm -f "${tmp}"; return 1; }
    [[ "${pin}" =~ ^[0-9]{8}$ ]] || { rm -f "${tmp}"; return 1; }
    if ! {
        printf '# Created by the rpi-netmgr installer. Updates never overwrite this file.\n'
        printf 'BIND_ADDR=0.0.0.0:8080\n'
        printf 'RUST_LOG=info\n'
        printf 'BLE_ENABLED=true\n'
        printf 'BLE_PIN=%s\n' "${pin}"
        printf '# Unset: the Pi'\''s hostname (sanitized, max 20 bytes). Set to override:\n'
        printf '# BLE_DEVICE_NAME=<name>\n'
        printf '# BLE_IFACE=wlan0\n'
    } >"${tmp}" || ! chown root:root "${tmp}" || ! chmod 0600 "${tmp}"; then
        rm -f "${tmp}"
        return 1
    fi
    # `ln` fails if ENV_FILE appeared meanwhile, so it is never overwritten.
    if ! ln "${tmp}" "${ENV_FILE}"; then
        rm -f "${tmp}"
        return 1
    fi
    rm -f "${tmp}"
    NEW_PIN="${pin}"
}

# --- install / update ---------------------------------------------------------

# Makes release $1 the running one: switch `current`, install its unit,
# (new release only) create the env file, reload/enable/restart, wait for
# active and, if $3 is set, for a healthy response with version $3.
# Returns non-zero if any step fails; the caller rolls back.
activate_release() {
    local name="$1" with_env="$2" want_version="${3:-}"
    switch_current "${name}" || { log "could not switch current to ${name}"; return 1; }
    install_unit_from "${name}" || { log "could not install the unit of ${name}"; return 1; }
    if [[ "${with_env}" == yes ]]; then
        ensure_env_file || { log "could not create ${ENV_FILE}"; return 1; }
    fi
    restart_service || return 1
    wait_active || { log "${UNIT_NAME} did not become active on ${name}"; return 1; }
    if [[ -n "${want_version}" ]]; then
        health_check "${want_version}" || return 1
    fi
}

# Installs the files extracted in WORK_DIR/x as a new release and activates
# it; rolls back to the previous release on failure.
install_release() {
    local tag="$1" x="${WORK_DIR}/x" prev name

    [[ ! -L "${BASE_DIR}" && ! -L "${RELEASES_DIR}" ]] || die "${BASE_DIR} or ${RELEASES_DIR} is a symlink"
    mkdir -p "${RELEASES_DIR}"
    chown root:root "${BASE_DIR}" "${RELEASES_DIR}"
    chmod 0755 "${BASE_DIR}" "${RELEASES_DIR}"

    prev="$(current_release)"
    name="$(new_release_name)"
    NEW_RELEASE="${name}"
    mkdir -m 0755 "${RELEASES_DIR}/${name}"
    if ! install -o root -g root -m 0755 "${x}/${BIN_NAME}" "${RELEASES_DIR}/${name}/${BIN_NAME}" \
        || ! install -o root -g root -m 0644 "${x}/${UNIT_NAME}" "${RELEASES_DIR}/${name}/${UNIT_NAME}" \
        || ! printf '%s\n' "${tag}" >"${RELEASES_DIR}/${name}/${VERSION_NAME}" \
        || ! chmod 0644 "${RELEASES_DIR}/${name}/${VERSION_NAME}"; then
        die "could not populate release ${name}"  # cleanup() removes it
    fi
    log "release ${name} (${tag}) -> ${RELEASES_DIR}/${name}"

    # Every step from here on is covered by the rollback below. HUP is
    # ignored so a dropped SSH session can't stop it half-way.
    trap '' HUP
    if activate_release "${name}" yes "${tag#v}"; then
        NEW_RELEASE=""
        log "${UNIT_NAME} is active and healthy (release ${name}, ${tag})"
        prune_releases
        return 0
    fi

    log "activation of release ${name} failed"
    journal_tail
    if [[ -n "${prev}" && -d "${RELEASES_DIR}/${prev}" ]]; then
        log "rolling back to ${prev}"
        if activate_release "${prev}" no; then
            log "rolled back to ${prev}; ${UNIT_NAME} is active"
        else
            log "rollback to ${prev} failed too"
            journal_tail
        fi
        # cleanup() deletes the failed release unless `current` still points at it.
    else
        NEW_RELEASE=""  # nothing to roll back to; keep it for inspection
        log "no previous release to roll back to (see: journalctl -u ${UNIT_NAME})"
    fi
    if [[ -n "${NEW_PIN}" ]]; then
        log "${ENV_FILE} was created; show the Bluetooth PIN with: sudo grep BLE_PIN ${ENV_FILE}"
    fi
    exit 1
}

primary_ip() {
    local ip
    ip="$(ip -4 -o route get 1.1.1.1 2>/dev/null \
        | awk '{ for (i = 1; i < NF; i++) if ($i == "src") { print $(i + 1); exit } }' || true)"
    if [[ ! "${ip}" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
        ip="$(hostname -I 2>/dev/null | awk '{ print $1 }' || true)"
    fi
    printf '%s\n' "${ip:-unknown}"
}

print_summary() {
    local tag="$1" host port ip
    read -r host port < <(health_target)
    ip="$(primary_ip)"
    cat <<EOF

rpi-netmgr ${tag} is installed and running.
  IP address: ${ip}
  HTTP API:   http://${ip}:${port}/api/v1 (health: /api/v1/health)
EOF
    if [[ -n "${NEW_PIN}" ]]; then
        printf '  Bluetooth PIN (shown once, keep it): %s\n' "${NEW_PIN}"
    fi
    cat <<EOF

Next steps:
  1. On your Android phone, download and install the app
     (rpi-netmgr-app-${tag}.apk) from:
       ${GH_REPO_URL}/releases/tag/${tag}
     Allow installs from unknown sources when asked.
  2. In the app, add this Pi over Bluetooth and enter the PIN.
     Show the PIN again any time with: sudo grep BLE_PIN ${ENV_FILE}

Update later with:
  curl -fsSL https://raw.githubusercontent.com/${GH_OWNER}/${GH_REPO}/main/install.sh | sudo bash -s -- --update
EOF
}

do_install() {
    local update="$1" tag="$2" cur installed

    require_platform
    require_network_manager
    cur="$(current_release)"
    if [[ "${update}" == yes && ( -z "${cur}" || ! -e "${UNIT_DEST}" ) ]]; then
        die "rpi-netmgr is not installed; run without --update to install it"
    fi
    take_lock
    ensure_packages
    command -v curl >/dev/null 2>&1 || die "curl not found"

    WORK_DIR="$(mktemp -d /root/.rpi-netmgr-installer.XXXXXX)"
    chmod 0700 "${WORK_DIR}"

    if [[ -z "${tag}" ]]; then
        log "looking up the latest release"
        tag="$(latest_tag)"
    fi
    log "release: ${tag}"

    installed=""
    [[ -n "${cur}" ]] && installed="$(release_version "${cur}")"
    if [[ -n "${installed}" ]]; then
        log "installed: ${installed}"
        if [[ "${installed}" == "${tag}" ]]; then
            log "already up to date (${tag})"
            return 0
        fi
    elif [[ -n "${cur}" ]]; then
        log "installed: release ${cur} (version unknown)"
    fi

    fetch_release "${tag}"
    install_release "${tag}"
    print_summary "${tag}"
}

# --- uninstall ----------------------------------------------------------------

# Every uninstall step runs; a failed step is recorded, never fatal.
UNINSTALL_FAILURES=0
UNINSTALL_SUMMARY=()

step_ok() {
    log "ok: $1"
    UNINSTALL_SUMMARY+=("ok      $1")
}
step_warn() {
    log "warning: $1"
    UNINSTALL_SUMMARY+=("warning $1")
}
step_failed() {
    log "FAILED: $1"
    UNINSTALL_SUMMARY+=("FAILED  $1")
    UNINSTALL_FAILURES=$((UNINSTALL_FAILURES + 1))
}

# Asks on the terminal (stdin is the curl pipe). Exits 2 unless confirmed.
confirm_uninstall() {
    local answer=""
    if ! { exec 3<>/dev/tty; } 2>/dev/null; then
        usage_error "--uninstall needs --yes when there is no terminal to confirm on"
    fi
    {
        printf 'This resets everything rpi-netmgr changed (VPNs, hotspots, routes, firewall\n'
        printf 'tables, forwarding, Wi-Fi profiles added through the app except the one in\n'
        printf 'use) and removes the service, %s, %s,\n' "${BASE_DIR}" "${STATE_DIR}"
        printf '%s and the deploy helper if present. Packages are kept.\n' "${ENV_FILE}"
        printf 'Uninstall rpi-netmgr? [y/N] '
    } >&3
    IFS= read -r answer <&3 || true
    exec 3>&-
    case "${answer}" in
        y | Y | yes | YES | Yes) ;;
        *)
            printf 'rpi-netmgr: not confirmed; nothing was changed\n' >&2
            exit 2
            ;;
    esac
}

# Reads STAGING_DIR from DEPLOY_CONF without executing it. The file must be a
# regular root-owned file that only root can write.
read_staging_dir() {
    [[ -f "${DEPLOY_CONF}" && ! -L "${DEPLOY_CONF}" ]] || die "${DEPLOY_CONF} is not a regular file"
    local owner mode
    owner="$(stat -c %u "${DEPLOY_CONF}")"
    mode="$(stat -c %a "${DEPLOY_CONF}")"
    [[ "${owner}" == 0 ]] || die "${DEPLOY_CONF} must be owned by root"
    (( (8#${mode} & 8#022) == 0 )) || die "${DEPLOY_CONF} must not be group/world writable"

    local line value="" count=0
    while IFS= read -r line || [[ -n "${line}" ]]; do
        case "${line}" in
            '' | '#'*) continue ;;
            STAGING_DIR=*)
                value="${line#STAGING_DIR=}"
                count=$((count + 1))
                ;;
            *) die "unexpected line in ${DEPLOY_CONF}" ;;
        esac
    done <"${DEPLOY_CONF}"
    (( count == 1 )) || die "${DEPLOY_CONF} must set STAGING_DIR exactly once"
    validate_abs_path "${value}" || die "invalid STAGING_DIR in ${DEPLOY_CONF}"
    printf '%s\n' "${value}"
}

# Absolute path made of safe characters only, without `.`/`..` components.
validate_abs_path() {
    local p="$1"
    [[ "${p}" =~ ^/[A-Za-z0-9._/-]+$ ]] || return 1
    [[ "/${p}/" != *'/../'* && "/${p}/" != *'/./'* && "${p}" != *'//'* ]] || return 1
}

# Succeeds if the service is no longer active afterwards.
uninstall_stop_service() {
    log "step: stop ${UNIT_NAME}"
    if [[ -e "${UNIT_DEST}" || -L "${UNIT_DEST}" ]] || systemctl is-active --quiet "${UNIT_NAME}"; then
        systemctl stop "${UNIT_NAME}" 9>&- || log "systemctl stop ${UNIT_NAME} returned an error"
    fi
    if systemctl is-active --quiet "${UNIT_NAME}"; then
        step_failed "stop ${UNIT_NAME} (still active)"
        return 1
    fi
    step_ok "stop ${UNIT_NAME}"
}

# Succeeds if binary $1 has the `reset --all` mode (an older binary ignores
# the arguments and starts the full server; it must never run here).
supports_reset() {
    local bin="$1"
    [[ -f "${bin}" && ! -L "${bin}" && -x "${bin}" ]] || return 1
    grep -aqF -- "${RESET_USAGE}" "${bin}"
}

# Prints the binary to reset with: the current release's if it has the reset
# mode, else the newest release's that does. Fails if none has it.
reset_binary() {
    local cur r
    cur="$(current_release)"
    if [[ -n "${cur}" ]] && supports_reset "${RELEASES_DIR}/${cur}/${BIN_NAME}"; then
        printf '%s\n' "${RELEASES_DIR}/${cur}/${BIN_NAME}"
        return 0
    fi
    while IFS= read -r r; do
        if supports_reset "${RELEASES_DIR}/${r}/${BIN_NAME}"; then
            log "the current release has no reset mode; using release ${r}" >&2
            printf '%s\n' "${RELEASES_DIR}/${r}/${BIN_NAME}"
            return 0
        fi
    done < <(list_releases | sort -r)
    return 1
}

# Runs `rpi-netmgr-server reset --all` as a transient systemd service with
# the service's own EnvironmentFile, so the env file is parsed exactly as
# systemd parses it for rpi-netmgr.service (never by this shell).
# $1 = yes if the service is stopped (the reset must not race the server).
uninstall_reset() {
    local stopped="$1" bin what="reset (${BIN_NAME} reset --all)"
    log "step: ${what}, timeout ${RESET_TIMEOUT}s"
    if [[ "${stopped}" != yes ]]; then
        step_failed "${what}: skipped, ${UNIT_NAME} is still running"
        return 0
    fi
    if ! bin="$(reset_binary)"; then
        step_failed "${what}: binary has no reset mode; nothing was reset"
        return 0
    fi
    log "running ${bin} reset --all as ${RESET_UNIT}"
    # A leftover unit of an earlier, interrupted uninstall would block the name.
    systemctl stop "${RESET_UNIT}" 9>&- 2>/dev/null || true
    systemctl reset-failed "${RESET_UNIT}" 9>&- 2>/dev/null || true

    # --pipe hands our stdout/stderr to the service; systemd-run waits and
    # exits with the service's exit status. RuntimeMaxSec bounds the service;
    # the outer `timeout` is only a safety net for systemd-run itself (the
    # leftover-unit step stops the unit if that ever fires). `tee -p` keeps
    # reading after the SSH session drops, so the binary never hits a broken
    # pipe.
    local -a st
    set +e
    timeout --kill-after=10 "$((RESET_TIMEOUT + 30))" \
        systemd-run --wait --pipe --collect \
        --unit="${RESET_UNIT}" \
        -p "EnvironmentFile=-${ENV_FILE}" \
        -p "RuntimeMaxSec=${RESET_TIMEOUT}" \
        -p TimeoutStopSec=15 \
        "${bin}" reset --all \
        </dev/null 2>&1 9>&- | tee -p /dev/null 9>&-
    st=("${PIPESTATUS[@]}")
    set -e
    case "${st[0]}" in
        0) step_ok "${what}" ;;
        1) step_failed "${what}: some categories failed, or the unit failed/timed out (see the JSON lines and systemd-run's result above)" ;;
        124 | 137) step_failed "${what}: systemd-run did not return within $((RESET_TIMEOUT + 30))s" ;;
        *) step_failed "${what}: exit code ${st[0]} (see systemd-run's output above)" ;;
    esac
}

# Stops and forgets leftover transient units (VPN tunnels, firewall and
# routing oneshots). Best effort: the reset already stops what it knows.
uninstall_leftover_units() {
    log "step: stop leftover rpi-netmgr-* units"
    if systemctl stop 'rpi-netmgr-*' 9>&- && systemctl reset-failed 'rpi-netmgr-*' 9>&-; then
        step_ok "stop leftover rpi-netmgr-* units"
    else
        step_warn "stop leftover rpi-netmgr-* units (check: systemctl list-units 'rpi-netmgr-*')"
    fi
}

uninstall_unit() {
    local what="disable and remove ${UNIT_DEST}" ok=yes
    log "step: ${what}"
    if [[ -e "${UNIT_DEST}" || -L "${UNIT_DEST}" ]]; then
        systemctl disable --quiet "${UNIT_NAME}" 9>&- || { log "systemctl disable failed"; ok=no; }
        rm -f -- "${UNIT_DEST}" || { log "could not remove ${UNIT_DEST}"; ok=no; }
    fi
    # In case `disable` failed or the unit file was already gone.
    rm -f -- "/etc/systemd/system/multi-user.target.wants/${UNIT_NAME}" || ok=no
    systemctl daemon-reload 9>&- || { log "systemctl daemon-reload failed"; ok=no; }
    systemctl reset-failed "${UNIT_NAME}" 9>&- 2>/dev/null || true
    if [[ "${ok}" == yes && ! -e "${UNIT_DEST}" ]]; then
        step_ok "${what}"
    else
        step_failed "${what}"
    fi
}

# Removes fixed path $1 (recursively). Absent counts as success.
uninstall_remove() {
    local p="$1"
    log "step: remove ${p}"
    if [[ ! -e "${p}" && ! -L "${p}" ]]; then
        step_ok "remove ${p} (absent)"
        return 0
    fi
    if rm -rf -- "${p}" && [[ ! -e "${p}" && ! -L "${p}" ]]; then
        step_ok "remove ${p}"
    else
        step_failed "remove ${p}"
    fi
}

# Removes the staging dir recorded in DEPLOY_CONF (validated like
# pi-install.sh does, plus: its last component must be STAGING_NAME). Only
# exists on Pis that were set up with deploy.sh.
uninstall_staging() {
    local staging
    log "step: remove the deploy.sh staging dir"
    if [[ ! -e "${DEPLOY_CONF}" && ! -L "${DEPLOY_CONF}" ]]; then
        step_ok "remove the deploy.sh staging dir (none recorded)"
        return 0
    fi
    if ! staging="$(read_staging_dir)"; then
        step_failed "remove the staging dir: ${DEPLOY_CONF} is invalid"
        return 0
    fi
    if [[ "$(basename "${staging}")" != "${STAGING_NAME}" || "${staging}" == "/${STAGING_NAME}" ]]; then
        step_failed "remove the staging dir: refusing unexpected path ${staging}"
        return 0
    fi
    # rm -rf on the path itself never follows a symlink there.
    uninstall_remove "${staging}"
}

do_uninstall() {
    local yes="$1"
    [[ "${yes}" == yes ]] || confirm_uninstall
    take_lock

    # The SSH session can drop mid-way (e.g. the reset deletes the Wi-Fi
    # profile it runs over). Keep going: no SIGHUP, writes just fail.
    trap '' HUP PIPE
    log "uninstalling rpi-netmgr"

    local stopped=no
    uninstall_stop_service && stopped=yes
    uninstall_reset "${stopped}"
    uninstall_leftover_units
    uninstall_unit
    uninstall_remove "${BASE_DIR}"
    uninstall_remove "${STATE_DIR}"
    uninstall_remove "${ENV_FILE}"
    uninstall_staging
    uninstall_remove "${HELPER_PATH}"
    uninstall_remove "${SUDOERS_FILE}"
    uninstall_remove "${DEPLOY_CONF}"
    # The lock file we hold lives here; flock keeps working on the unlinked
    # file until this process exits.
    uninstall_remove "${LOCK_DIR}"
    exec 9>&-

    log "summary:"
    local line p
    for line in "${UNINSTALL_SUMMARY[@]}"; do
        printf '  %s\n' "${line}" || true
    done
    local -a kept=()
    for p in "${PACKAGES[@]}"; do
        package_installed "${p}" && kept+=("${p}")
    done
    log "packages kept: ${kept[*]:-none} (remove any you don't need with apt-get)"
    log "not removed: Bluetooth bonds of paired phones, and the Wi-Fi connection in use"
    if (( UNINSTALL_FAILURES > 0 )); then
        log "uninstall finished with ${UNINSTALL_FAILURES} failed step(s); fix them by hand"
        exit "${UNINSTALL_FAILED_EXIT}"
    fi
    log "uninstall complete"
}

# --- main ---------------------------------------------------------------------

main() {
    local update=no uninstall=no yes=no tag=""
    while (( $# > 0 )); do
        case "$1" in
            -h | --help) show_help; exit 0 ;;
            --update) update=yes ;;
            --uninstall) uninstall=yes ;;
            --yes | -y) yes=yes ;;
            --version)
                (( $# >= 2 )) || usage_error "--version needs a tag, e.g. --version v1.0.0"
                tag="$2"
                shift
                ;;
            --version=*) tag="${1#--version=}" ;;
            *) usage_error "unknown argument: $(printf '%q' "$1")" ;;
        esac
        shift
    done

    if [[ -n "${tag}" && ! "${tag}" =~ ${TAG_RE} ]]; then
        usage_error "invalid version $(printf '%q' "${tag}"); expected vX.Y.Z, e.g. v1.0.0"
    fi
    if [[ "${uninstall}" == yes && ( "${update}" == yes || -n "${tag}" ) ]]; then
        usage_error "--uninstall can't be combined with --update or --version"
    fi
    if [[ "${yes}" == yes && "${uninstall}" != yes ]]; then
        usage_error "--yes is only used with --uninstall"
    fi

    require_root
    require_systemd
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    if [[ "${uninstall}" == yes ]]; then
        do_uninstall "${yes}"
    else
        do_install "${update}" "${tag}"
    fi
}

# stdin is the curl pipe when run as `curl … | sudo bash -s --`: nothing in
# main may read the rest of it (the uninstall prompt reads /dev/tty).
main "$@" </dev/null
