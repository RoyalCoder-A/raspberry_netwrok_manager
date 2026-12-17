#!/usr/bin/env bash
# Builds and publishes a release of rpi-netmgr on GitHub.
#
# Usage:  scripts/release.sh <X.Y.Z> [--yes] [--dry-run] [--notes-file <file>]
#
#   --yes               publish without the interactive confirmation
#   --dry-run           run checks, gates, builds and assets, then stop before
#                       tagging, pushing or publishing. Repository checks
#                       (branch, clean tree, origin, gh login) and a missing
#                       release key only warn, and no version is edited or
#                       committed (the versions must already be X.Y.Z).
#   --notes-file <f>    release notes (Markdown); default: --generate-notes
#
# Steps (see docs/RELEASING.md):
#   1. checks: semver, main + clean + level with origin/main, tag is new,
#      Docker running, gh logged in, frontend/android/key.properties + keystore
#   2. set versions (backend/Cargo.toml, frontend/pubspec.yaml), refresh
#      Cargo.lock, commit "Release vX.Y.Z" if anything changed
#   3. gates: cargo fmt --check, cargo clippy -D warnings, flutter analyze
#   4. builds: backend/deploy/build-arm64.sh, flutter build apk --release
#      --target-platform android-arm,android-arm64 (no x86_64),
#      check the APK is not signed with the debug key
#   5. assets in dist/vX.Y.Z/ with SHA256SUMS
#   6. summary, confirmation, annotated tag, push, gh release create
#
# Nothing from key.properties is ever printed. Must stay compatible with
# macOS's /bin/bash 3.2.
set -euo pipefail

readonly REPO_SLUG="RoyalCoder-A/raspberry_netwrok_manager"
readonly MAIN_BRANCH="main"
readonly BIN_NAME="rpi-netmgr-server"
readonly UNIT_NAME="rpi-netmgr.service"
readonly DEBUG_CN="CN=Android Debug"

die() {
    printf 'release: error: %s\n' "$*" >&2
    exit 1
}
warn() {
    printf 'release: warning: %s\n' "$*" >&2
}
step() {
    printf '\n==> %s\n' "$*"
}
usage() {
    sed -n '2,13p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd "${script_dir}/.." && pwd)"
readonly script_dir repo_root
readonly backend_dir="${repo_root}/backend"
readonly frontend_dir="${repo_root}/frontend"
readonly key_props="${frontend_dir}/android/key.properties"

# --- arguments -------------------------------------------------------------
version=""
assume_yes=0
dry_run=0
notes_file=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --yes) assume_yes=1 ;;
        --dry-run) dry_run=1 ;;
        --notes-file)
            [[ $# -ge 2 && -n "$2" ]] || die "--notes-file needs a file"
            notes_file="$2"
            shift
            ;;
        -h | --help)
            usage
            exit 0
            ;;
        -*) die "unknown option: $1 (see --help)" ;;
        *)
            [[ -z "${version}" ]] || die "unexpected argument: $1"
            version="$1"
            ;;
    esac
    shift
done
readonly assume_yes dry_run

[[ -n "${version}" ]] || {
    usage >&2
    exit 2
}

# Semver core only (no pre-release/build). Minor and patch stay below 100 so
# the Android build number X*10000 + Y*100 + Z always increases.
if [[ ! "${version}" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]?)\.(0|[1-9][0-9]?)$ ]]; then
    die "version must be X.Y.Z (no leading v, minor/patch < 100), got: ${version}"
fi
v_major="${BASH_REMATCH[1]}"
v_minor="${BASH_REMATCH[2]}"
v_patch="${BASH_REMATCH[3]}"
[[ ${#v_major} -le 5 ]] || die "major version too large"
build_number=$((v_major * 10000 + v_minor * 100 + v_patch))
readonly version build_number
readonly tag="v${version}"
readonly pubspec_version="${version}+${build_number}"

if [[ -n "${notes_file}" ]]; then
    [[ -f "${notes_file}" && -r "${notes_file}" ]] || die "notes file not readable: ${notes_file}"
    notes_file="$(cd "$(dirname "${notes_file}")" && pwd)/$(basename "${notes_file}")"
fi
readonly notes_file

readonly dist_dir="${repo_root}/dist/${tag}"
readonly tarball_name="rpi-netmgr-${tag}-linux-arm64.tar.gz"
readonly apk_name="rpi-netmgr-app-${tag}.apk"

# In a dry run, repository/publishing preconditions only warn.
soft_fail() {
    if [[ ${dry_run} -eq 1 ]]; then
        warn "$* (ignored: --dry-run)"
    else
        die "$*"
    fi
}

tmp_dir=""
cleanup() {
    if [[ -n "${tmp_dir}" && -d "${tmp_dir}" ]]; then
        rm -rf "${tmp_dir}"
    fi
}
trap cleanup EXIT

cd "${repo_root}"

# Reads one key from key.properties into stdout, never printing the file.
# Accepts "key=value", "key = value" and "key:value"; strips CR and edge spaces.
prop_value() {
    local key="$1" line
    line="$(grep -E "^[[:space:]]*${key}[[:space:]]*[=:]" "${key_props}" | head -n 1 || true)"
    [[ -n "${line}" ]] || return 0
    line="${line#*[=:]}"
    line="${line%$'\r'}"
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    printf '%s' "${line}"
}

cargo_version() {
    awk '
        /^\[workspace\.package\]/ { in_pkg = 1; next }
        /^\[/ { in_pkg = 0 }
        in_pkg && /^version[[:space:]]*=/ {
            v = $0; sub(/^[^"]*"/, "", v); sub(/".*$/, "", v); print v; exit
        }
    ' "${backend_dir}/Cargo.toml"
}

pubspec_current() {
    sed -n -E 's/^version:[[:space:]]*([^[:space:]#]+).*$/\1/p' "${frontend_dir}/pubspec.yaml"
}

sha256_file() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$@"
    else
        shasum -a 256 "$@"
    fi
}

# --- 1. checks -------------------------------------------------------------
mode_note=""
[[ ${dry_run} -eq 0 ]] || mode_note=" (dry run)"
step "Checks for ${tag}${mode_note}"

for cmd in git cargo flutter docker tar awk sed grep; do
    command -v "${cmd}" >/dev/null 2>&1 || die "${cmd} not found"
done
command -v sha256sum >/dev/null 2>&1 || command -v shasum >/dev/null 2>&1 ||
    die "neither sha256sum nor shasum found"

branch="$(git rev-parse --abbrev-ref HEAD)"
[[ "${branch}" == "${MAIN_BRANCH}" ]] || soft_fail "not on ${MAIN_BRANCH} (on ${branch})"

if [[ -n "$(git status --porcelain)" ]]; then
    soft_fail "working tree is not clean (commit or stash first)"
fi

git fetch --quiet origin "${MAIN_BRANCH}" --tags || soft_fail "git fetch origin failed"
head_sha="$(git rev-parse HEAD)"
origin_sha="$(git rev-parse --verify --quiet "origin/${MAIN_BRANCH}" || true)"
if [[ -z "${origin_sha}" ]]; then
    soft_fail "origin/${MAIN_BRANCH} not found"
elif [[ "${head_sha}" != "${origin_sha}" ]]; then
    # Resuming after a failed run: the only local commit is our release commit.
    parent_sha="$(git rev-parse --verify --quiet 'HEAD^' || true)"
    subject="$(git log -1 --format=%s HEAD)"
    if [[ "${parent_sha}" == "${origin_sha}" && "${subject}" == "Release ${tag}" ]]; then
        printf 'resuming: HEAD is the unpushed "Release %s" commit\n' "${tag}"
    else
        soft_fail "HEAD is not level with origin/${MAIN_BRANCH} (pull or push first)"
    fi
fi

if git rev-parse --verify --quiet "refs/tags/${tag}" >/dev/null; then
    die "tag ${tag} already exists locally"
fi
remote_tag_rc=0
git ls-remote --exit-code --tags origin "refs/tags/${tag}" >/dev/null 2>&1 || remote_tag_rc=$?
case "${remote_tag_rc}" in
    0) die "tag ${tag} already exists on origin" ;;
    2) ;;
    *) soft_fail "could not query tags on origin (git ls-remote exit ${remote_tag_rc})" ;;
esac

docker info >/dev/null 2>&1 || die "the Docker daemon is not running (open -a Docker)"

if ! command -v gh >/dev/null 2>&1; then
    soft_fail "gh (GitHub CLI) not found"
elif ! gh auth status >/dev/null 2>&1; then
    soft_fail "gh is not logged in (gh auth login)"
else
    gh_slug="$(gh repo view --json nameWithOwner -q .nameWithOwner 2>/dev/null || true)"
    if [[ "${gh_slug}" != "${REPO_SLUG}" ]]; then
        soft_fail "gh repo view reports '${gh_slug}', expected ${REPO_SLUG}"
    fi
    if gh release view "${tag}" --repo "${REPO_SLUG}" >/dev/null 2>&1; then
        die "GitHub release ${tag} already exists"
    fi
fi

[[ -f "${repo_root}/install.sh" ]] || die "install.sh is missing in the repo root"
if ! git ls-files --error-unmatch install.sh >/dev/null 2>&1; then
    soft_fail "install.sh is not committed (the release must ship the tagged copy)"
fi

have_release_key=0
if [[ -f "${key_props}" ]]; then
    git check-ignore -q "${key_props}" || die "frontend/android/key.properties is not gitignored"
    for key in storePassword keyPassword keyAlias storeFile; do
        [[ -n "$(prop_value "${key}")" ]] || die "key.properties: ${key} is missing or empty"
    done
    store_file="$(prop_value storeFile)"
    # Gradle resolves storeFile with file() in the app module.
    case "${store_file}" in
        /*) store_path="${store_file}" ;;
        *) store_path="${frontend_dir}/android/app/${store_file}" ;;
    esac
    [[ -f "${store_path}" ]] || die "key.properties: storeFile does not exist (path not shown)"
    if [[ "${store_path}" == "${repo_root}/"* ]] && ! git check-ignore -q "${store_path}"; then
        die "the keystore is inside the repo and not gitignored"
    fi
    have_release_key=1
    unset store_file store_path
else
    soft_fail "frontend/android/key.properties is missing (see docs/RELEASING.md)"
fi
readonly have_release_key

if [[ -n "${notes_file}" ]]; then
    printf 'release notes: %s\n' "${notes_file}"
else
    printf 'release notes: generated by GitHub\n'
fi

# --- 2. versions -----------------------------------------------------------
step "Versions: backend ${version}, app ${pubspec_version}"

cur_cargo="$(cargo_version)"
cur_pubspec="$(pubspec_current)"
[[ -n "${cur_cargo}" ]] || die "no [workspace.package] version in backend/Cargo.toml"
[[ "$(grep -c '^version:' "${frontend_dir}/pubspec.yaml")" -eq 1 ]] ||
    die "expected exactly one top-level 'version:' line in frontend/pubspec.yaml"

if [[ "${cur_cargo}" != "${version}" || "${cur_pubspec}" != "${pubspec_version}" ]]; then
    if [[ ${dry_run} -eq 1 ]]; then
        die "versions are ${cur_cargo} / ${cur_pubspec}; a dry run does not edit them (run without --dry-run, or dry-run the current version)"
    fi
    # Only the version line inside [workspace.package].
    sed -i.bak -E '/^\[workspace\.package\]/,/^\[/ s/^version[[:space:]]*=[[:space:]]*"[^"]*"[[:space:]]*$/version = "'"${version}"'"/' \
        "${backend_dir}/Cargo.toml"
    sed -i.bak -E 's/^version:[[:space:]]*[^[:space:]#]+[[:space:]]*$/version: '"${pubspec_version}"'/' \
        "${frontend_dir}/pubspec.yaml"
    rm -f "${backend_dir}/Cargo.toml.bak" "${frontend_dir}/pubspec.yaml.bak"
    [[ "$(cargo_version)" == "${version}" ]] || die "failed to set the version in backend/Cargo.toml"
    [[ "$(pubspec_current)" == "${pubspec_version}" ]] || die "failed to set the version in frontend/pubspec.yaml"
fi

if [[ ${dry_run} -eq 1 ]]; then
    # No edits in a dry run; the arm64 build uses --locked and fails if
    # Cargo.lock is stale.
    printf 'versions match; dry run: Cargo.lock not refreshed, nothing committed\n'
else
    (cd "${backend_dir}" && { cargo update -w --offline --quiet || cargo update -w --quiet; }) ||
        die "cargo update -w failed"
fi

if [[ ${dry_run} -eq 0 && -n "$(git status --porcelain -- backend/Cargo.toml backend/Cargo.lock frontend/pubspec.yaml)" ]]; then
    git add -- backend/Cargo.toml backend/Cargo.lock frontend/pubspec.yaml
    git commit --quiet -m "Release ${tag}"
    printf 'committed "Release %s"\n' "${tag}"
elif [[ ${dry_run} -eq 0 ]]; then
    printf 'versions already set, nothing to commit\n'
fi

# --- 3. quality gates ------------------------------------------------------
step "Quality gates"
(cd "${backend_dir}" && cargo fmt --check) || die "cargo fmt --check failed"
(cd "${backend_dir}" && cargo clippy --all-targets -- -D warnings) || die "cargo clippy failed"
(cd "${frontend_dir}" && flutter analyze) || die "flutter analyze failed"

# --- 4. builds -------------------------------------------------------------
step "Build backend (linux/arm64)"
"${backend_dir}/deploy/build-arm64.sh" >/dev/null || die "backend build failed"
readonly server_bin="${backend_dir}/target/linux-arm64/release/${BIN_NAME}"
[[ -f "${server_bin}" ]] || die "missing ${server_bin}"

step "Build Android APK (release)"
# One APK for real devices only (32- and 64-bit ARM); x86_64 is emulator-only.
(cd "${frontend_dir}" && flutter build apk --release --target-platform android-arm,android-arm64) ||
    die "flutter build apk failed"
readonly built_apk="${frontend_dir}/build/app/outputs/flutter-apk/app-release.apk"
[[ -f "${built_apk}" ]] || die "missing ${built_apk}"

step "Check APK signature"
find_apksigner() {
    local sdk dir best=""
    if command -v apksigner >/dev/null 2>&1; then
        command -v apksigner
        return 0
    fi
    for sdk in "${ANDROID_HOME:-}" "${ANDROID_SDK_ROOT:-}" "${HOME}/Library/Android/sdk" "${HOME}/Android/Sdk"; do
        [[ -n "${sdk}" && -d "${sdk}/build-tools" ]] || continue
        best="$(find "${sdk}/build-tools" -mindepth 1 -maxdepth 1 -type d -exec basename {} \; |
            sort -t. -k1,1n -k2,2n -k3,3n | tail -n 1)"
        dir="${sdk}/build-tools/${best}"
        if [[ -n "${best}" && -x "${dir}/apksigner" ]]; then
            printf '%s\n' "${dir}/apksigner"
            return 0
        fi
    done
    return 1
}

if apksigner_bin="$(find_apksigner)"; then
    cert_info="$("${apksigner_bin}" verify --print-certs "${built_apk}")" ||
        die "apksigner verify failed"
    cert_dn="$(printf '%s\n' "${cert_info}" | sed -n 's/^Signer #1 certificate DN: //p' | head -n 1)"
elif command -v keytool >/dev/null 2>&1; then
    cert_info="$(keytool -printcert -jarfile "${built_apk}")" || die "keytool -printcert failed"
    cert_dn="$(printf '%s\n' "${cert_info}" | sed -n 's/^Owner: //p' | head -n 1)"
else
    die "neither apksigner (Android SDK build-tools) nor keytool found"
fi
# keytool only reads v1 (JAR) signatures; APKs with minSdk >= 24 are often
# v2/v3-only, so apksigner is the reliable path.
[[ -n "${cert_dn}" ]] ||
    die "could not read the APK signing certificate (install Android SDK build-tools for apksigner, or set ANDROID_HOME)"
printf 'APK signer: %s\n' "${cert_dn}"
case "${cert_dn}" in
    *"${DEBUG_CN}"*)
        if [[ ${dry_run} -eq 1 && ${have_release_key} -eq 0 ]]; then
            warn "APK is signed with the debug key (no key.properties; a real release stops here)"
        else
            die "APK is signed with the debug key, not the release key"
        fi
        ;;
esac

# --- 5. assets -------------------------------------------------------------
step "Assets in dist/${tag}/"
rm -rf "${dist_dir}"
mkdir -p "${dist_dir}"
tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/rpi-netmgr-release.XXXXXX")"

stage="${tmp_dir}/stage"
mkdir -p "${stage}"
install -m 0755 "${server_bin}" "${stage}/${BIN_NAME}"
install -m 0644 "${backend_dir}/deploy/${UNIT_NAME}" "${stage}/${UNIT_NAME}"
printf '%s\n' "${tag}" >"${stage}/VERSION"
chmod 0644 "${stage}/VERSION"

# Root-owned entries, no macOS metadata (._ files / xattrs).
tar_version="$(tar --version 2>/dev/null || true)"
if [[ "${tar_version}" == *bsdtar* ]]; then
    COPYFILE_DISABLE=1 tar -czf "${dist_dir}/${tarball_name}" -C "${stage}" \
        --uid 0 --gid 0 --uname root --gname root --no-xattrs --no-mac-metadata \
        "${BIN_NAME}" "${UNIT_NAME}" VERSION
else
    tar -czf "${dist_dir}/${tarball_name}" -C "${stage}" \
        --owner=0 --group=0 --numeric-owner \
        "${BIN_NAME}" "${UNIT_NAME}" VERSION
fi

cp "${built_apk}" "${dist_dir}/${apk_name}"
install -m 0755 "${repo_root}/install.sh" "${dist_dir}/install.sh"

# Bare file names, so `sha256sum -c SHA256SUMS` works on the Pi.
(cd "${dist_dir}" && sha256_file "${tarball_name}" "${apk_name}" install.sh >SHA256SUMS)
(cd "${dist_dir}" && sha256_file -c SHA256SUMS >/dev/null) || die "SHA256SUMS self-check failed"

readonly assets=(
    "${dist_dir}/${tarball_name}"
    "${dist_dir}/${apk_name}"
    "${dist_dir}/install.sh"
    "${dist_dir}/SHA256SUMS"
)

# --- 6. summary + publish --------------------------------------------------
step "Summary"
printf 'repo:    %s\n' "${REPO_SLUG}"
printf 'tag:     %s\n' "${tag}"
printf 'commit:  %s %s\n' "$(git rev-parse --short HEAD)" "$(git log -1 --format=%s HEAD)"
printf 'app:     %s\n' "${pubspec_version}"
printf 'assets:\n'
for f in "${assets[@]}"; do
    printf '  %-45s %s bytes\n' "$(basename "${f}")" "$(wc -c <"${f}" | tr -d ' ')"
done
printf 'SHA256SUMS:\n'
sed 's/^/  /' "${dist_dir}/SHA256SUMS"

if [[ ${dry_run} -eq 1 ]]; then
    printf '\nDry run: stopping before tag, push and GitHub release.\n'
    exit 0
fi

if [[ ${assume_yes} -ne 1 ]]; then
    [[ -t 0 ]] || die "no TTY to confirm; pass --yes to publish"
    printf '\nPublish %s to github.com/%s (tag, push, release)? [y/N] ' "${tag}" "${REPO_SLUG}"
    answer=""
    read -r answer || true
    case "${answer}" in
        y | Y | yes | YES) ;;
        *)
            printf 'Not published. Assets stay in dist/%s/.\n' "${tag}"
            exit 1
            ;;
    esac
fi

step "Publish ${tag}"
git tag -a "${tag}" -m "Release ${tag}"
git push --atomic origin "${MAIN_BRANCH}" "refs/tags/${tag}" ||
    die "push failed; the local tag ${tag} exists (delete with: git tag -d ${tag})"

if [[ -n "${notes_file}" ]]; then
    notes_args=(--notes-file "${notes_file}")
else
    notes_args=(--generate-notes)
fi
gh release create "${tag}" "${assets[@]}" \
    --repo "${REPO_SLUG}" --title "${tag}" --verify-tag "${notes_args[@]}" ||
    die "gh release create failed; the tag is pushed. Retry: gh release create ${tag} dist/${tag}/* --repo ${REPO_SLUG} --title ${tag} --verify-tag --generate-notes"

printf '\nPublished https://github.com/%s/releases/tag/%s\n' "${REPO_SLUG}" "${tag}"
