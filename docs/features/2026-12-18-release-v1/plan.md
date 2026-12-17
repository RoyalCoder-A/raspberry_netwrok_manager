# Release v1.0.0: GitHub releases, one-line installer, README
**Request:** ok now here is the plan: 1. Build bother back and frontend for release (make them both v1.0.0) and put them on the github release pages. 2. Add a script that installs dependencies (like openvpn) then download the binary from github and install it on the machine easilly, with an --update option for future to update to next version 3. Add a README to describe how to install it
**Status:** APPROVED

## Goal
Version 1.0.0 of the backend (linux/arm64) and the Android app (a release-signed APK) is published on the GitHub releases page by one local script. Anyone can install it on a Pi with one command, and the same script updates it (`--update`), pins a version (`--version`) or uninstalls it (`--uninstall`). A root README explains installation.

## Decisions / answered questions
- Q: The repo is private. → A: **Make it public.** Before that, the full git history is scanned for secrets. The switch itself is an explicit step you confirm (see "Rollout").
- Q: App artifact? → A: **A release-signed Android APK.** You create the keystore once, and it stays outside the repo. iOS is out of scope.
- Q: How are releases built? → A: **A local script**, `scripts/release.sh <X.Y.Z>`.
- Q: Installer options? → A: install, `--update`, `--version vX.Y.Z`, `--uninstall`, and SHA-256 checksum verification.
- Lead decisions (change in review if needed):
  - **License:** a `LICENSE` file with MIT, which matches the `license = "MIT"` already in `Cargo.toml`. A public repo needs one.
  - **Same layout as `deploy.sh`:** the installer uses `/opt/rpi-netmgr/releases/<UTC timestamp>/`, the `current` symlink, the same unit, `/etc/rpi-netmgr.env` and `/var/lib/rpi-netmgr`. Each release dir also gets a `VERSION` file. So `deploy.sh` (for development) and `install.sh` work on the same Pi. The installer does **not** install the sudoers deploy helper; its `--uninstall` removes the helper if it exists.
  - **NetworkManager is required, but the installer never switches network stacks.** If NetworkManager isn't active, it stops with instructions, because switching could cut off the SSH session.
  - **Packages:** `network-manager openvpn nftables iproute2 procps bluez curl ca-certificates` via `apt-get`. Debian or Raspberry Pi OS **64-bit (aarch64)** only.
  - **Version numbers:**
    - Backend: `workspace.package.version`, which is also what `/health` reports.
    - App: `version: X.Y.Z+N` in `pubspec.yaml`, with build number `N = X*10000 + Y*100 + Z`, so 1.0.0 → `+10000`.
    - `release.sh` sets both and commits "Release vX.Y.Z".

## Approach

### Release assets (tag `vX.Y.Z`)
- `rpi-netmgr-vX.Y.Z-linux-arm64.tar.gz`: `rpi-netmgr-server`, `rpi-netmgr.service` and `VERSION`.
- `rpi-netmgr-app-vX.Y.Z.apk`
- `install.sh`: a copy of the script at that tag.
- `SHA256SUMS`: covering the three files above.
- Release notes: from `--notes-file` if given; otherwise `gh release create --generate-notes`.

### `scripts/release.sh <X.Y.Z> [--yes]`
1. **Checks:**
   - the version is semver;
   - you are on `main`, with a clean tree, level with `origin/main`;
   - tag `vX.Y.Z` doesn't exist yet, locally or on GitHub;
   - Docker is running and `gh` is logged in;
   - `frontend/android/key.properties` exists and its keystore file exists.
2. Set the versions in `backend/Cargo.toml` and `frontend/pubspec.yaml`, refresh `Cargo.lock` (`cargo update -w --offline` or `cargo check`), and commit if anything changed.
3. Run the quality gates: `cargo fmt --check`, `cargo clippy --all-targets -D warnings` and `flutter analyze`.
4. Build: `backend/deploy/build-arm64.sh` and `flutter build apk --release`. Check that the APK is signed with the release key, not the debug key (`apksigner verify --print-certs`, or `keytool -printcert -jarfile`).
5. Put the assets in `dist/vX.Y.Z/` (gitignored), with `SHA256SUMS`.
6. Show a summary. Then, after `--yes` or an interactive `y`:
   - create the annotated tag;
   - push the commit and the tag;
   - run `gh release create vX.Y.Z <assets> --title "vX.Y.Z" --verify-tag`.

   No secret is ever printed.

### Android signing
- `frontend/android/app/build.gradle.kts` reads `frontend/android/key.properties` (`storeFile`, `storePassword`, `keyAlias`, `keyPassword`).
  - If the file exists, release builds use that key.
  - If not, they fall back to the debug key, so `flutter run --release` keeps working for development. `release.sh` refuses to run without the file.
- `.gitignore` gets `key.properties`, `*.jks`, `*.keystore` and `dist/`.
- `docs/RELEASING.md` gives the one-time `keytool -genkeypair` command. You run it yourself; nobody else ever sees the passwords. It also says to back up the keystore: if it's lost, users must uninstall the app to update it.

### `install.sh` (repo root; run as `curl -fsSL https://raw.githubusercontent.com/RoyalCoder-A/raspberry_netwrok_manager/main/install.sh | sudo bash -s -- [options]`)
- **Options:**
  - none: install the latest release;
  - `--update`: needs an existing install;
  - `--version vX.Y.Z`: a specific release, for install or update, including a downgrade;
  - `--uninstall [--yes]`;
  - `--help`.

  Unknown arguments → exit 2.
- **Common checks:** running as root, `aarch64`, systemd, `apt-get`. The owner and repo are constants. The tag must match `^v[0-9]+\.[0-9]+\.[0-9]+$`.
- **Install / update:**
  1. `apt-get update` and install the packages (skipped on `--update` when they're all present).
  2. Check that NetworkManager is active.
  3. Resolve the tag: the latest one comes from `https://api.github.com/repos/<owner>/<repo>/releases/latest` and is parsed with `sed`/`grep`, since `jq` isn't required.
  4. If the tag equals the installed `VERSION`, say "already up to date" and exit 0.
  5. Download the tarball and `SHA256SUMS` over HTTPS into a root-only temp dir, verify with `sha256sum -c` (it must match), and extract.
  6. Check that the binary is an aarch64 ELF.
  7. Install the release dir (timestamp name, plus `VERSION`), the unit (with `ExecStart=/opt/rpi-netmgr/current/rpi-netmgr-server` checked), and `/etc/rpi-netmgr.env` with a random 8-digit `BLE_PIN` if the file is missing. The PIN is printed once.
  8. Switch `current` atomically, then `daemon-reload`, `enable` and `restart`.
  9. Health check: `curl http://127.0.0.1:8080/api/v1/health`; the reported version must match. On failure, switch back to the previous release and restart, as `pi-install.sh` does.
  10. Keep the last 3 releases.
  11. Print the installed version, the IP and the next steps (install the app, add the Pi over Bluetooth with the PIN).
- **`--uninstall`:** requires `--yes`, or a typed `y` when a TTY is available. It does the same as `pi-install.sh --uninstall`:
  1. stop the service;
  2. run the reset via `systemd-run`, using a binary that has the reset mode;
  3. remove leftover units, the unit, `/opt/rpi-netmgr`, `/var/lib/rpi-netmgr`, `/etc/rpi-netmgr.env` and `/run/rpi-netmgr`;
  4. remove the deploy helper, the sudoers rule and the deploy config if they exist.
  
  Packages are kept (it prints which ones were installed). The Wi-Fi profile in use is kept.
- **Safety:** `set -euo pipefail`, no `eval`, temp dirs cleaned up on exit, a lock against running twice, and no secrets in the logs.

### Documentation
- `README.md` (root, new). Added later at the user's request: a **"What is this?"** pitch with example use cases and the two parts (Pi backend and Android app), then a **Quick start** of 3–5 steps, both before the detailed sections. The rest of the content:
  - what it is and what it can do (Wi-Fi, free interfaces, hotspot, OpenVPN, routes, reset);
  - requirements (Pi with a 64-bit OS, NetworkManager, Bluetooth);
  - **Install** (the one-liner), **Update**, **Specific version**, **Uninstall**;
  - **The app**: download the APK from Releases, allow installs from unknown sources, add the Pi over Bluetooth with the PIN, find the PIN later with `sudo grep BLE_PIN /etc/rpi-netmgr.env`;
  - first steps, troubleshooting (journalctl, port 8080, NetworkManager missing), a security note (the API is on the LAN, protected by a bearer token);
  - a "Development" section linking `backend/README.md`, `deploy.sh` and `docs/RELEASING.md`.
- `docs/RELEASING.md` (new): the one-time keystore setup, `scripts/release.sh X.Y.Z`, what it does, how to recover from errors.
- `LICENSE` (new, MIT).
- `backend/README.md`: a short pointer to the root README for end-user installs. Only a short section; the rest stays.

### Rollout (after the implementation passes validation)
1. You create the keystore and `key.properties`, following `docs/RELEASING.md`.
2. A secret scan of the whole history, using `gitleaks` if available, plus a grep for tokens, keys and PINs. I report the result.
3. **You confirm**, then the repo becomes public (`gh repo edit --visibility public --accept-visibility-change-consequences`).
4. **You confirm**, then `scripts/release.sh 1.0.0` publishes v1.0.0.
5. Optional, with your OK: on the Pi, run `install.sh --update` from GitHub to check the real path. The Pi already runs this layout, built by `deploy.sh`.

## Work packages
### WP1 — Release tooling + Android signing + version bump
- Owns files: `scripts/release.sh` (new), `frontend/android/app/build.gradle.kts`, `.gitignore`, `frontend/.gitignore`, `backend/Cargo.toml` (version), `backend/Cargo.lock`, `frontend/pubspec.yaml` (version)
- Depends on: none
- Tasks: everything under "Release assets", "`scripts/release.sh`" and "Android signing". Set the versions to 1.0.0 / `1.0.0+10000` now, so the release commit is a no-op.
- Acceptance criteria:
  - [ ] AC1.1 `release.sh` runs the checks, gates, builds, signature check, assets and checksums in the order described. It publishes nothing without confirmation and prints no secrets.
  - [ ] AC1.2 Gradle uses `key.properties` when it's present and the debug key otherwise. The key files and `dist/` are gitignored.
  - [ ] AC1.3 The backend reports version 1.0.0 and the app is `1.0.0+10000`.
  - [ ] AC1.4 `bash -n` and `shellcheck` are clean. `flutter build apk --release` (debug-key fallback) and `cargo clippy` still pass.

### WP2 — Installer
- Owns files: `install.sh` (new)
- Depends on: none (it uses the asset names and the layout above, and reads `backend/deploy/pi-install.sh` and `rpi-netmgr.service` for compatibility, without editing them)
- Tasks: everything under "`install.sh`".
- Acceptance criteria:
  - [ ] AC2.1 Install, `--update`, `--version`, `--uninstall` and `--help` behave as described; anything else exits 2.
  - [ ] AC2.2 Downloads come only from the fixed owner/repo over HTTPS. Checksum verification and the aarch64 check are required, and the tag format is validated.
  - [ ] AC2.3 The layout matches `deploy.sh`/`pi-install.sh` (timestamp release dirs, `current`, unit, env, keep 3), plus `VERSION`. A failed health check rolls back.
  - [ ] AC2.4 The NetworkManager check never changes the network stack. The PIN is printed only when the env file is created.
  - [ ] AC2.5 Uninstall matches `pi-install.sh --uninstall` (reset via `systemd-run`, only a binary with the reset mode, the in-use Wi-Fi kept) and also removes the deploy helper, the sudoers rule and the deploy config.
  - [ ] AC2.6 `bash -n` and `shellcheck` are clean. The script also works when piped from curl (`bash -s --`).

### WP3 — Documentation + license
- Owns files: `README.md` (new, root), `docs/RELEASING.md` (new), `LICENSE` (new), `backend/README.md` (a short pointer section only)
- Depends on: none (written from this plan; the validators check it against WP1 and WP2)
- Tasks: everything under "Documentation".
- Acceptance criteria:
  - [ ] AC3.1 The README covers install, update, specific version, uninstall, the app, first steps, troubleshooting and security, and its commands match `install.sh`.
  - [ ] AC3.2 `RELEASING.md` covers keystore creation and backup, `release.sh` usage and recovery. Its commands match `release.sh`.
  - [ ] AC3.3 `LICENSE` is MIT, with the year and the copyright holder `RoyalCoder-A`.

## Out of scope
- iOS builds, Play Store publishing, CI/GitHub Actions, automatic updates on the Pi, removing apt packages on uninstall, and 32-bit or non-Debian systems.

## Risks / notes
- **Publishing is irreversible.** Once public, the history may be cached or forked. That's why the secret scan runs first, and why the visibility switch and the release each need your explicit confirmation.
- **The repo name has a typo** (`raspberry_netwrok_manager`). URLs use the current name. Renaming later breaks the raw `install.sh` URL, although GitHub redirects repo URLs.
- **Losing the keystore** means users can't update the app in place.
- **Unauthenticated GitHub API:** the "latest" lookup is limited to 60 requests/hour per IP, which is fine for installs.
