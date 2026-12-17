#!/usr/bin/env bash
# Cross-builds rpi-netmgr-server for the Raspberry Pi (linux/arm64, Debian 13
# "trixie", glibc 2.41) inside Docker. On Apple Silicon the arm64 container runs
# natively, so there is no emulation.
#
# Usage:  backend/deploy/build-arm64.sh
# Output: backend/target/linux-arm64/release/rpi-netmgr-server
#
# The host's backend/target/release is never touched: the container uses
# CARGO_TARGET_DIR=target/linux-arm64. Cargo's registry and git caches live in
# the named Docker volumes below, so only the first build downloads crates.
#
# Must stay compatible with macOS's /bin/bash 3.2.
set -euo pipefail

# Pinned toolchain image. Rust >= 1.85 is needed for edition 2024; the trixie
# variant matches the Pi's glibc so the binary links against the same libc.
readonly RUST_IMAGE="rust:1.100.1-trixie"
# Local image = RUST_IMAGE + build deps (libdbus-1-dev, pkg-config) for bluer.
readonly BUILD_IMAGE="rpi-netmgr-build:1.100.1-trixie"
readonly REGISTRY_VOLUME="rpi-netmgr-cargo-registry"
readonly GIT_VOLUME="rpi-netmgr-cargo-git"
readonly TARGET_SUBDIR="target/linux-arm64"
readonly BIN_NAME="rpi-netmgr-server"

die() {
    printf 'build-arm64: %s\n' "$*" >&2
    exit 1
}

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
backend_dir="$(cd "${script_dir}/.." && pwd)"
readonly script_dir backend_dir

if [[ $# -ne 0 ]]; then
    die "takes no arguments"
fi

command -v docker >/dev/null 2>&1 || die "docker not found. Install Docker Desktop."
if ! docker info >/dev/null 2>&1; then
    die "the Docker daemon is not running. Start Docker Desktop (open -a Docker) and retry."
fi

host_uid="$(id -u)"
host_gid="$(id -g)"
[[ "${host_uid}" =~ ^[0-9]+$ && "${host_gid}" =~ ^[0-9]+$ ]] || die "unexpected uid/gid"

# Build the toolchain image once (cached by tag). The Dockerfile is passed on
# stdin, so no build context from the repo is sent to the daemon.
if ! docker image inspect "${BUILD_IMAGE}" >/dev/null 2>&1; then
    printf 'build-arm64: creating build image %s (one-time)\n' "${BUILD_IMAGE}" >&2
    docker build --platform linux/arm64 -t "${BUILD_IMAGE}" - <<EOF
FROM ${RUST_IMAGE}
RUN apt-get update \\
 && apt-get install -y --no-install-recommends libdbus-1-dev pkg-config \\
 && rm -rf /var/lib/apt/lists/*
EOF
fi

mkdir -p "${backend_dir}/${TARGET_SUBDIR}"

# The container runs as root (the cargo cache volumes are root-owned). Files it
# creates under target/linux-arm64 are handed back to the host user afterwards,
# even if the build fails, so the host never ends up with root-owned files.
# (Docker Desktop on macOS maps bind-mount ownership to the host user anyway;
# the chown matters on Linux hosts.)
# shellcheck disable=SC2016 # expanded inside the container, not here
docker run --rm --platform linux/arm64 \
    -v "${backend_dir}:/work" \
    -w /work \
    -v "${REGISTRY_VOLUME}:/usr/local/cargo/registry" \
    -v "${GIT_VOLUME}:/usr/local/cargo/git" \
    -e "CARGO_TARGET_DIR=/work/${TARGET_SUBDIR}" \
    -e "HOST_UID=${host_uid}" \
    -e "HOST_GID=${host_gid}" \
    "${BUILD_IMAGE}" \
    bash -euo pipefail -c '
        trap '\''chown -R "${HOST_UID}:${HOST_GID}" "${CARGO_TARGET_DIR}"'\'' EXIT
        cargo build --release --locked -p rpi-netmgr-server
    '

out="${backend_dir}/${TARGET_SUBDIR}/release/${BIN_NAME}"
[[ -f "${out}" ]] || die "build finished but ${out} is missing"

if command -v file >/dev/null 2>&1; then
    desc="$(file -b "${out}")"
    case "${desc}" in
        *ELF*64-bit*aarch64*) ;;
        *) die "unexpected binary type: ${desc}" ;;
    esac
fi

printf '%s\n' "${out}"
