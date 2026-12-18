# Release v1.0.0: GitHub releases, one-line installer, README
**Date:** 2026-12-18 · **Rounds:** 3 · **Status:** Done and released. The repo is public, and v1.0.0 is published at https://github.com/RoyalCoder-A/raspberry_netwrok_manager/releases/tag/v1.0.0. All 4 assets were verified from outside with an unauthenticated download and `shasum -c`.

## What
- `scripts/release.sh X.Y.Z` builds the arm64 backend and a release-signed, ARM-only Android APK, writes checksums, and after confirmation tags, pushes and publishes a GitHub release.
- On a Pi, `curl -fsSL …/install.sh | sudo bash` installs the dependencies and the latest release. The same script does `--update`, `--version vX.Y.Z` and `--uninstall`.
- A root README explains what the project is, with a quick start and all install steps.
- The backend and the app are both at v1.0.0.

## How
- **Release script** — `scripts/release.sh`.
  - Checks before it does anything: clean `main` level with origin, no existing tag, `gh` and Docker ready, and a valid `key.properties`.
  - Then it sets the versions, runs the lint and analyze gates, builds, and checks the APK is signed with the release key (via `apksigner`).
  - Assets go to `dist/vX.Y.Z/` with `SHA256SUMS`.
  - After confirmation: annotated tag, atomic push, `gh release create --verify-tag`.
  - `--dry-run` stops before tagging.
- **Signing** — `frontend/android/app/build.gradle.kts`.
  - Release builds use `key.properties` if it's present, otherwise the debug key.
  - Release builds strip x86 and x86_64 native libraries, so the APK is ARM-only (35 MB).
  - Key files and `dist/` are gitignored.
- **Installer** — `install.sh`.
  - Downloads use only the fixed repo over HTTPS. The tag format is validated, the checksum must match, the archive may only hold the expected files, the binary must be aarch64, and VERSION and `/health` must both report the expected version.
  - It uses the same layout as `deploy.sh`, adds a VERSION file to each release, rolls back if the health check fails, and keeps 3 releases.
  - It checks that NetworkManager is active before installing anything, and installs only the packages that are missing.
  - Uninstall works like `deploy.sh --uninstall` and also removes the deploy helper.
  - The whole script runs from `main()` on its last line, so a truncated download can't run half of it.
- **Versions** — backend 1.0.0 (`/health` reports it); app `1.0.0+10000` (build number = X·10000+Y·100+Z).
- **Docs and licenses** — `README.md`, `docs/RELEASING.md`, an MIT `LICENSE`, and the OFL texts for the bundled fonts (in the repo and inside the APK).

## Changed files
- `scripts/release.sh`, `install.sh` (new): the release and install tooling
- `frontend/android/app/build.gradle.kts`, `.gitignore`, `frontend/.gitignore`: signing, ARM-only, ignores
- `backend/Cargo.toml`, `backend/Cargo.lock`, `frontend/pubspec.yaml`: v1.0.0, plus the font license assets
- `frontend/lib/main.dart`: registers the font licenses
- `README.md`, `docs/RELEASING.md`, `LICENSE`, `design/fonts/README.md`, `frontend/assets/fonts/OFL-*.txt` (new), `backend/README.md` (pointer): docs and licenses

## How to use / test
- Release: create the keystore and `key.properties` (`docs/RELEASING.md`), commit everything, then run `scripts/release.sh 1.0.0`.
- Install on a Pi: `curl -fsSL https://raw.githubusercontent.com/RoyalCoder-A/raspberry_netwrok_manager/main/install.sh | sudo bash`.
- Checks: `bash -n` and `shellcheck` (both scripts), cargo fmt and clippy, `flutter analyze`, and `release.sh 1.0.0 --dry-run` all pass.

## Notes
- **Not yet run for real:** publishing, and an install, update or uninstall from GitHub. That needs the public repo and the published release.
- **Changes from the plan (all accepted by the validators):**
  - The NetworkManager check runs before any package is installed.
  - Only missing packages are installed.
  - The PIN is shown once, in the final summary.
  - The APK is ARM-only, which makes it smaller.
  - The bundled fonts' OFL licenses were added.
  - The README opens with "What is this?" and a Quick start, at your request.
- **Secret scan:** no leaks found. Your commit email and one LAN IP stay visible once the repo is public; you accepted that.
- **Signature check:** `apksigner` (Android SDK build-tools) is effectively required, because `keytool` can't read APKs that have only v2/v3 signatures.
