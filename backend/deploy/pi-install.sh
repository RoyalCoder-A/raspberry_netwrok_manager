#!/usr/bin/env bash
# rpi-netmgr install helper. Installed on the Pi as
#   /usr/local/sbin/rpi-netmgr-install   (root:root 0755)
# by pi-bootstrap.sh. /etc/sudoers.d/rpi-netmgr lets the deploy user run it
# without a password, with exactly these argument lists:
#
#   rpi-netmgr-install              install the staged build
#   rpi-netmgr-install --rollback   point `current` at the previous release
#   rpi-netmgr-install --uninstall  reset everything the app changed, then
#                                   remove the service, its files, the
#                                   sudoers rule, the deploy config and this
#                                   helper (see do_uninstall)
#   rpi-netmgr-install --version    print HELPER_VERSION
#
# Exit codes: 0 success, 1 error, 2 usage, 3 uninstall finished with errors
# (every step still ran; the summary lists the failed ones).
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

readonly HELPER_VERSION="4"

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
# Uninstall only.
readonly HELPER_PATH=/usr/local/sbin/rpi-netmgr-install
readonly SUDOERS_FILE=/etc/sudoers.d/rpi-netmgr
readonly STATE_DIR=/var/lib/rpi-netmgr
readonly STAGING_NAME=rpi-netmgr-staging
# Upper bound for `rpi-netmgr-server reset --all` (RuntimeMaxSec of its
# transient unit; the binary stops itself after 170 s).
readonly RESET_TIMEOUT=180
readonly RESET_UNIT=rpi-netmgr-uninstall-reset.service
# Printed by binaries that have the `reset --all` mode (USAGE in
# crates/server/src/main.rs). Keep in sync.
readonly RESET_USAGE='usage: rpi-netmgr-server [reset --all]'
readonly UNINSTALL_FAILED_EXIT=3

# `|| true`: during --uninstall the SSH session may drop (stdout becomes a
# broken pipe); logging must never abort the remaining steps.
log() { printf 'rpi-netmgr-install: %s\n' "$*" || true; }
die() {
    printf 'rpi-netmgr-install: ERROR: %s\n' "$*" >&2
    exit 1
}

usage() {
    printf 'usage: rpi-netmgr-install [--rollback | --uninstall | --version]\n' >&2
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
    # exits with the service's exit status (not --quiet: on failure it prints
    # the unit's result, e.g. "timeout"). RuntimeMaxSec bounds the service;
    # the outer `timeout` is only a safety net for systemd-run itself (the
    # leftover-unit step stops the unit if that ever fires). `tee -p` keeps
    # reading after the SSH session drops (e.g. the reset removed the Wi-Fi
    # profile it ran over), so the binary never hits a broken pipe.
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

# Removes the staging dir recorded in DEPLOY_CONF (validated like an install
# does, plus: its last component must be STAGING_NAME).
uninstall_staging() {
    local staging
    log "step: remove the staging dir"
    if [[ ! -e "${DEPLOY_CONF}" && ! -L "${DEPLOY_CONF}" ]]; then
        step_warn "staging dir unknown (${DEPLOY_CONF} missing); remove ~/${STAGING_NAME} by hand"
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
    uninstall_remove "${SUDOERS_FILE}"
    uninstall_remove "${DEPLOY_CONF}"
    # The lock file we hold lives here; flock keeps working on the unlinked
    # file until this process exits.
    uninstall_remove "${LOCK_DIR}"
    exec 9>&-
    # Last: bash keeps reading this script from its open file descriptor.
    uninstall_remove "${HELPER_PATH}"

    log "summary:"
    local line
    for line in "${UNINSTALL_SUMMARY[@]}"; do
        printf '  %s\n' "${line}" || true
    done
    log "not removed: Bluetooth bonds of paired phones (see the README to remove them by hand)"
    if (( UNINSTALL_FAILURES > 0 )); then
        log "uninstall finished with ${UNINSTALL_FAILURES} failed step(s); fix them by hand (the helper and sudoers rule are gone)"
        exit "${UNINSTALL_FAILED_EXIT}"
    fi
    log "uninstall complete"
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
                --uninstall) mode=uninstall ;;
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
        uninstall) do_uninstall ;;
    esac
}

main "$@"
