#!/usr/bin/env bash
# One-time (idempotent) setup on the Pi. The user runs it in their own terminal,
# because sudo asks for their password:
#
#   ssh -t <user>@<host> 'sudo bash ~/rpi-netmgr-staging/pi-bootstrap.sh'
#
# It:
#   1. installs pi-install.sh from the staging dir as
#      /usr/local/sbin/rpi-netmgr-install (root:root 0755),
#   2. records the staging dir in /etc/rpi-netmgr-deploy.conf (root 0644),
#   3. creates /opt/rpi-netmgr,
#   4. writes /etc/sudoers.d/rpi-netmgr (0440, checked with `visudo -cf`)
#      allowing SUDO_USER to run only that helper, with exact arguments
#      (none, --rollback, --uninstall, --version),
#   5. runs the first install.
#
# Re-running it is safe; it is also how an updated helper gets installed.
set -euo pipefail
umask 022
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export LC_ALL=C

readonly HELPER_DEST=/usr/local/sbin/rpi-netmgr-install
readonly DEPLOY_CONF=/etc/rpi-netmgr-deploy.conf
readonly SUDOERS_DEST=/etc/sudoers.d/rpi-netmgr
readonly BASE_DIR=/opt/rpi-netmgr
readonly RELEASES_DIR=/opt/rpi-netmgr/releases
readonly STAGING_NAME=rpi-netmgr-staging

log() { printf 'pi-bootstrap: %s\n' "$*"; }
die() {
    printf 'pi-bootstrap: ERROR: %s\n' "$*" >&2
    exit 1
}

[[ $# -eq 0 ]] || die "takes no arguments"
[[ "${EUID}" -eq 0 ]] || die "run with sudo: sudo bash ~/${STAGING_NAME}/pi-bootstrap.sh"

user="${SUDO_USER:-}"
[[ -n "${user}" ]] || die "SUDO_USER is not set. Run it through sudo from your normal user."
[[ "${user}" =~ ^[a-z_][a-z0-9_-]*$ ]] || die "unsupported user name '${user}'"
[[ "${user}" != root ]] || die "run it with sudo from the deploy user, not as root"

home="$(getent passwd "${user}" | cut -d: -f6)"
[[ "${home}" =~ ^/[A-Za-z0-9._/-]+$ && "/${home}/" != *'/../'* ]] \
    || die "unsupported home directory for ${user}"
staging="${home}/${STAGING_NAME}"
[[ -d "${staging}" && ! -L "${staging}" ]] || die "${staging} missing. Run deploy.sh first."

helper_src="${staging}/pi-install.sh"
sums="${staging}/SHA256SUMS"
[[ -f "${helper_src}" && ! -L "${helper_src}" ]] || die "${helper_src} missing"
[[ -f "${sums}" && ! -L "${sums}" ]] || die "${sums} missing"

# Copy first, then verify the copy, so the file can't change in between.
work="$(mktemp -d)"
trap 'rm -rf -- "${work}"' EXIT
cp -- "${helper_src}" "${work}/pi-install.sh"
want="$(awk '$2 == "pi-install.sh" && length($1) == 64 { print $1 }' "${sums}")"
got="$(sha256sum "${work}/pi-install.sh" | awk '{print $1}')"
[[ -n "${want}" && "${got}" == "${want}" ]] || die "pi-install.sh checksum mismatch"

# 1. Helper
install -o root -g root -m 0755 "${work}/pi-install.sh" "${HELPER_DEST}"
log "installed ${HELPER_DEST}"

# 2. Deploy config (read by the helper; never sourced)
conf_tmp="$(mktemp /etc/.rpi-netmgr-deploy.conf.XXXXXX)"
{
    printf '# Written by pi-bootstrap.sh. Read by %s.\n' "${HELPER_DEST}"
    printf 'STAGING_DIR=%s\n' "${staging}"
} >"${conf_tmp}"
chown root:root "${conf_tmp}"
chmod 0644 "${conf_tmp}"
mv -T "${conf_tmp}" "${DEPLOY_CONF}"
log "wrote ${DEPLOY_CONF} (STAGING_DIR=${staging})"

# 3. Install root
mkdir -p "${RELEASES_DIR}"
chown root:root "${BASE_DIR}" "${RELEASES_DIR}"
chmod 0755 "${BASE_DIR}" "${RELEASES_DIR}"

# 4. Sudoers drop-in. `""` = no arguments allowed. The temp name contains a
# dot, so sudo's includedir ignores it until it's renamed.
sudoers_tmp="$(mktemp /etc/sudoers.d/.rpi-netmgr.XXXXXX)"
{
    printf '# Managed by rpi-netmgr pi-bootstrap.sh. Allows only the deploy helper,\n'
    printf '# with exactly these argument lists.\n'
    printf '%s ALL=(root) NOPASSWD: %s "", %s --rollback, %s --uninstall, %s --version\n' \
        "${user}" "${HELPER_DEST}" "${HELPER_DEST}" "${HELPER_DEST}" "${HELPER_DEST}"
} >"${sudoers_tmp}"
chown root:root "${sudoers_tmp}"
chmod 0440 "${sudoers_tmp}"
if ! visudo -cf "${sudoers_tmp}" >/dev/null; then
    rm -f "${sudoers_tmp}"
    die "generated sudoers rule failed visudo -cf; nothing installed"
fi
mv -T "${sudoers_tmp}" "${SUDOERS_DEST}"
if ! visudo -c >/dev/null; then
    rm -f "${SUDOERS_DEST}"
    die "sudo configuration invalid after adding ${SUDOERS_DEST}; removed it"
fi
log "installed ${SUDOERS_DEST}"

# 5. First install
log "running ${HELPER_DEST}"
"${HELPER_DEST}"
