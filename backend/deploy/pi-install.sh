#!/usr/bin/env bash
# rpi-netmgr install helper. Installed on the Pi as
#   /usr/local/sbin/rpi-netmgr-install   (root:root 0755)
# by pi-bootstrap.sh. /etc/sudoers.d/rpi-netmgr lets the deploy user run it
# without a password, with exactly these argument lists:
#
#   rpi-netmgr-install              install the staged build
#   rpi-netmgr-install --rollback   point `current` at the previous release
#   rpi-netmgr-install --version    print HELPER_VERSION
#
# Security model: this runs as root on behalf of a non-root user. It never
# takes a path from argv or the environment. The only input location is the
# staging dir recorded in the root-owned /etc/rpi-netmgr-deploy.conf, and
# staged files are copied into a root-only temp dir before they're verified.
#
# Bump HELPER_VERSION on every change to this file. deploy.sh also compares the
# file's SHA-256, so a changed helper always requires re-running the bootstrap.
set -euo pipefail
umask 022
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export LC_ALL=C

readonly HELPER_VERSION="3"

readonly DEPLOY_CONF=/etc/rpi-netmgr-deploy.conf
readonly BASE_DIR=/opt/rpi-netmgr
readonly RELEASES_DIR=/opt/rpi-netmgr/releases
readonly CURRENT_LINK=/opt/rpi-netmgr/current
readonly UNIT_NAME=rpi-netmgr.service
readonly UNIT_DEST=/etc/systemd/system/rpi-netmgr.service
readonly ENV_FILE=/etc/rpi-netmgr.env
readonly LOCK_DIR=/run/rpi-netmgr
readonly BIN_NAME=rpi-netmgr-server
readonly SUMS_NAME=SHA256SUMS
readonly EXPECTED_EXEC="ExecStart=${CURRENT_LINK}/${BIN_NAME}"
readonly KEEP_RELEASES=3
# A start counts as healthy once the unit has been `active` for
# STABLE_SECONDS consecutive checks, within START_TIMEOUT seconds.
readonly STABLE_SECONDS=5
readonly START_TIMEOUT=25
readonly RELEASE_RE='^[0-9]{8}T[0-9]{6}Z(-[0-9]+)?$'

log() { printf 'rpi-netmgr-install: %s\n' "$*"; }
die() {
    printf 'rpi-netmgr-install: ERROR: %s\n' "$*" >&2
    exit 1
}

usage() {
    printf 'usage: rpi-netmgr-install [--rollback | --version]\n' >&2
    exit 2
}

# --- config -------------------------------------------------------------------

# Reads STAGING_DIR from DEPLOY_CONF without executing it. The file must be a
# regular root-owned file that only root can write.
read_staging_dir() {
    [[ -f "${DEPLOY_CONF}" && ! -L "${DEPLOY_CONF}" ]] \
        || die "${DEPLOY_CONF} missing. Run pi-bootstrap.sh first."
    local owner mode
    owner="$(stat -c %u "${DEPLOY_CONF}")"
    mode="$(stat -c %a "${DEPLOY_CONF}")"
    [[ "${owner}" == 0 ]] || die "${DEPLOY_CONF} must be owned by root"
    # Reject group/other write bits.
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

# --- verification -------------------------------------------------------------

# Prints the expected SHA-256 for file name $2 from sums file $1.
expected_sum() {
    local sums="$1" name="$2" result
    result="$(awk -v n="${name}" '
        ($2 == n || $2 == ("*" n)) && length($1) == 64 && $1 ~ /^[0-9a-f]+$/ { print $1; c++ }
        END { if (c != 1) exit 1 }
    ' "${sums}")" || return 1
    printf '%s\n' "${result}"
}

verify_sum() {
    local sums="$1" file="$2" name want got
    name="$(basename "${file}")"
    want="$(expected_sum "${sums}" "${name}")" || die "${SUMS_NAME} has no unique entry for ${name}"
    got="$(sha256sum "${file}" | awk '{print $1}')"
    [[ "${got}" == "${want}" ]] || die "checksum mismatch for ${name}"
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

# Newest release older than $1, or empty.
previous_release() {
    local cur="$1" r prev=""
    while IFS= read -r r; do
        [[ "${r}" < "${cur}" ]] && prev="${r}"
    done < <(list_releases)
    printf '%s\n' "${prev}"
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

# Installs the unit stored with release $1.
install_unit_from() {
    local name="$1"
    install -o root -g root -m 0644 "${RELEASES_DIR}/${name}/${UNIT_NAME}" "${UNIT_DEST}" || return 1
}

# Makes release $1 the running one: switch `current`, install its unit,
# (install only) create the env file, reload/enable/restart, wait for active.
# Returns non-zero if any step fails; the caller decides how to roll back.
activate_release() {
    local name="$1" with_env="$2"
    switch_current "${name}" || { log "could not switch current to ${name}"; return 1; }
    install_unit_from "${name}" || { log "could not install the unit of ${name}"; return 1; }
    if [[ "${with_env}" == yes ]]; then
        ensure_env_file || { log "could not create ${ENV_FILE}"; return 1; }
    fi
    restart_service || return 1
    wait_active || { log "${UNIT_NAME} did not become active on ${name}"; return 1; }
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

# `9>&-`: children must not inherit the lock fd (anything long-lived they
# spawn would otherwise hold the lock after this helper exits).
restart_service() {
    systemctl daemon-reload 9>&- || { log "systemctl daemon-reload failed"; return 1; }
    systemctl enable --quiet "${UNIT_NAME}" 9>&- || { log "systemctl enable failed"; return 1; }
    systemctl restart "${UNIT_NAME}" 9>&- || true  # judged by wait_active
}

journal_tail() {
    log "last journal lines for ${UNIT_NAME}:"
    journalctl -u "${UNIT_NAME}" -n 50 --no-pager || true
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
# overwrites. The PIN is printed once to stdout and written nowhere else.
ensure_env_file() {
    if [[ -e "${ENV_FILE}" || -L "${ENV_FILE}" ]]; then
        return 0
    fi
    local tmp pin
    tmp="$(umask 077 && mktemp /etc/.rpi-netmgr.env.XXXXXX)" || return 1
    pin="$(random_pin)" || { rm -f "${tmp}"; return 1; }
    [[ "${pin}" =~ ^[0-9]{8}$ ]] || { rm -f "${tmp}"; return 1; }
    if ! {
        printf '# Created by rpi-netmgr-install. Deploys never overwrite this file.\n'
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
    printf 'BLE_PIN (shown once): %s\n' "${pin}"
}

# --- commands -----------------------------------------------------------------

do_install() {
    local staging
    staging="$(read_staging_dir)"
    [[ -d "${staging}" && ! -L "${staging}" ]] || die "staging dir ${staging} missing"

    mkdir -p "${RELEASES_DIR}"
    chown root:root "${BASE_DIR}" "${RELEASES_DIR}"
    chmod 0755 "${BASE_DIR}" "${RELEASES_DIR}"

    # Copy staged files into a root-only dir first so the user can't swap them
    # between verification and install.
    local work f
    work="$(mktemp -d /root/.rpi-netmgr-install.XXXXXX)"
    # shellcheck disable=SC2064 # expand now: $work is fixed
    trap "rm -rf -- '${work}'" EXIT
    for f in "${SUMS_NAME}" "${BIN_NAME}" "${UNIT_NAME}"; do
        [[ -f "${staging}/${f}" && ! -L "${staging}/${f}" ]] || die "staged ${f} missing or not a regular file"
        cp -- "${staging}/${f}" "${work}/${f}"
    done

    verify_sum "${work}/${SUMS_NAME}" "${work}/${BIN_NAME}"
    verify_sum "${work}/${SUMS_NAME}" "${work}/${UNIT_NAME}"
    check_elf_aarch64 "${work}/${BIN_NAME}" || die "${BIN_NAME} is not an ELF aarch64 executable"
    grep -qxF "${EXPECTED_EXEC}" "${work}/${UNIT_NAME}" \
        || die "${UNIT_NAME} must contain '${EXPECTED_EXEC}'"
    log "checksums and binary type OK"

    local prev name
    prev="$(current_release)"
    name="$(new_release_name)"
    mkdir -m 0755 "${RELEASES_DIR}/${name}"
    if ! install -o root -g root -m 0755 "${work}/${BIN_NAME}" "${RELEASES_DIR}/${name}/${BIN_NAME}" \
        || ! install -o root -g root -m 0644 "${work}/${UNIT_NAME}" "${RELEASES_DIR}/${name}/${UNIT_NAME}"; then
        rm -rf -- "${RELEASES_DIR:?}/${name}"
        die "could not populate release ${name}"
    fi
    log "release ${name} -> ${RELEASES_DIR}/${name}"

    # Every step from here on is covered by the rollback below.
    if activate_release "${name}" yes; then
        log "${UNIT_NAME} is active (release ${name})"
        prune_releases
        return 0
    fi

    log "activation of release ${name} failed"
    journal_tail
    if [[ -n "${prev}" && -d "${RELEASES_DIR}/${prev}" ]]; then
        log "rolling back to ${prev}"
        if activate_release "${prev}" no; then
            log "rolled back to ${prev}; ${UNIT_NAME} is active"
            rm -rf -- "${RELEASES_DIR:?}/${name}"
        else
            log "rollback to ${prev} failed too"
            journal_tail
            # Only delete the failed release if `current` no longer points at it.
            [[ "$(current_release)" == "${name}" ]] || rm -rf -- "${RELEASES_DIR:?}/${name}"
        fi
    else
        log "no previous release to roll back to"
    fi
    exit 1
}

do_rollback() {
    local cur prev
    cur="$(current_release)"
    [[ -n "${cur}" ]] || die "no current release"
    prev="$(previous_release "${cur}")"
    [[ -n "${prev}" ]] || die "no release older than ${cur} to roll back to"
    log "rolling back ${cur} -> ${prev}"
    if activate_release "${prev}" no; then
        log "${UNIT_NAME} is active (release ${prev})"
        return 0
    fi
    log "rollback to ${prev} failed; restoring ${cur}"
    journal_tail
    if activate_release "${cur}" no; then
        log "restored ${cur}; ${UNIT_NAME} is active"
    else
        log "restoring ${cur} failed too"
        journal_tail
    fi
    exit 1
}

# Takes an exclusive lock in a root-only directory (R1: a lock in the
# world-writable /run/lock could be pre-created or held by any user).
take_lock() {
    if [[ -L "${LOCK_DIR}" ]]; then
        die "${LOCK_DIR} is a symlink"
    fi
    (umask 077 && mkdir -p "${LOCK_DIR}")
    [[ -d "${LOCK_DIR}" && ! -L "${LOCK_DIR}" ]] || die "${LOCK_DIR} is not a directory"
    [[ "$(stat -c %u "${LOCK_DIR}")" == 0 ]] || die "${LOCK_DIR} must be owned by root"
    chmod 0700 "${LOCK_DIR}"
    umask 077
    exec 9>"${LOCK_DIR}/install.lock"
    umask 022
    flock -n 9 || die "another rpi-netmgr-install is running"
}

main() {
    local mode=install
    case "$#" in
        0) ;;
        1)
            case "$1" in
                --version) printf '%s\n' "${HELPER_VERSION}"; exit 0 ;;
                --rollback) mode=rollback ;;
                *) usage ;;
            esac
            ;;
        *) usage ;;
    esac

    [[ "${EUID}" -eq 0 ]] || die "must run as root (sudo)"

    take_lock

    case "${mode}" in
        install) do_install ;;
        rollback) do_rollback ;;
    esac
}

main "$@"
