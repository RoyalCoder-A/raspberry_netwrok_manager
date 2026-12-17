# Releasing

A release is built and published from your own machine with one script, `scripts/release.sh`. It builds the backend for Linux arm64 and a release-signed Android APK, then publishes both on the GitHub Releases page under the tag `vX.Y.Z`. There is no CI.

## Prerequisites

- **Docker**, running (the arm64 backend build runs in a container; see `backend/deploy/build-arm64.sh`).
- **Rust** toolchain (`cargo fmt`, `cargo clippy`; the quality gates run on your machine).
- **Flutter** on the `PATH`.
- **Android SDK** with build-tools (Flutter's APK build, and `apksigner` for the signature check), plus a **JDK** (`keytool`).
- **GitHub CLI** `gh`, logged in with push rights to the repo: `gh auth status`.
- A clone of the repo on `main`, with a clean tree, level with `origin/main`.
- The release keystore and `frontend/android/key.properties` (below).

## One-time: the release keystore

Android only installs an update over an existing app when both are signed with the same key. Create the key once and keep it forever.

1. Create the keystore **outside the repo**. `keytool` asks for a password and a few name fields:
   ```sh
   keytool -genkeypair -v -keystore ~/rpi-netmgr-release.jks -keyalg RSA -keysize 2048 -validity 10000 -alias rpi-netmgr
   ```
2. Create `frontend/android/key.properties`:
   ```properties
   storePassword=<the keystore password>
   keyPassword=<the key password; the same one unless you chose another>
   keyAlias=rpi-netmgr
   storeFile=/absolute/path/to/rpi-netmgr-release.jks
   ```
   Use an absolute path for `storeFile`; Gradle doesn't expand `~`, and a relative path is resolved from `frontend/android/app/`.

**Never commit these files.** `key.properties`, `*.jks` and `*.keystore` are in `.gitignore`; check with `git status` that they don't show up. Nobody else needs the passwords, and the script never prints them.

**Back up the keystore and its passwords** (for example in a password manager). If they are lost, a new key can't update the installed app: every user has to uninstall the app (losing their saved Pis) and install the new one.

Without `key.properties`, release builds fall back to the debug key, so `flutter run --release` keeps working for development. `release.sh` refuses to run without it.

## Publishing a release

```sh
scripts/release.sh X.Y.Z [--dry-run] [--yes] [--notes-file <file>]
```

- `X.Y.Z`: the new version, without the `v` (for example `1.0.0`). The tag is `vX.Y.Z`.
- `--dry-run`: run the checks, gates, builds and assets, then stop before anything is tagged, pushed or published. The repository checks (branch, clean tree, `origin`, `gh` login, a committed `install.sh`) and a missing release key only warn. It edits and commits nothing, so the versions must already be `X.Y.Z` (dry-run the current version). Without a release key the APK is debug-signed, which is fine for a dry run only.
- `--yes`: don't ask before publishing. Otherwise it asks `[y/N]`, which needs a terminal.
- `--notes-file <file>`: use this Markdown file as the release notes. Without it, GitHub generates the notes from the commits since the last release.
- `--help`: show the usage.

What it does, in order:

1. **Checks** (it stops at the first failure):
   - the version is `X.Y.Z` without a leading `v`, with minor and patch below 100;
   - you are on `main`, the tree is clean and level with `origin/main` (one exception: an unpushed "Release vX.Y.Z" commit from an earlier failed run is picked up again);
   - the tag `vX.Y.Z` doesn't exist yet, locally or on GitHub, and neither does a GitHub release with that name;
   - Docker is running and `gh` is logged in for this repo;
   - `install.sh` is committed (the release ships the tagged copy);
   - `frontend/android/key.properties` exists, is gitignored, has all four keys, and its keystore file exists.
2. **Versions**: sets `version = "X.Y.Z"` in `backend/Cargo.toml` (`workspace.package`, also what `/api/v1/health` reports) and `version: X.Y.Z+N` in `frontend/pubspec.yaml`, refreshes `backend/Cargo.lock`, and commits "Release vX.Y.Z" if anything changed.
3. **Quality gates**: `cargo fmt --check`, `cargo clippy --all-targets -- -D warnings` and `flutter analyze`.
4. **Builds**: `backend/deploy/build-arm64.sh` and `flutter build apk --release --target-platform android-arm,android-arm64`. The APK is ARM-only (`armeabi-v7a` and `arm64-v8a`); release builds also strip x86/x86_64 native libraries in `frontend/android/app/build.gradle.kts`, so it won't install on x86 devices or emulators. Then it checks (with `apksigner verify --print-certs`, or `keytool -printcert -jarfile` when `apksigner` isn't found) that the APK is signed with the release key, not the debug key, and prints the signer's name.
5. **Assets**: puts everything into `dist/vX.Y.Z/` (gitignored) and writes `SHA256SUMS`.
6. **Publish**, after a summary (tag, commit, app version, assets, checksums) and your confirmation (`--yes` or a typed `y`):
   - creates the annotated tag `vX.Y.Z`;
   - pushes `main` and the tag together (`git push --atomic`);
   - runs `gh release create vX.Y.Z <assets> --title "vX.Y.Z" --verify-tag` with the notes.

Afterwards, check the [Releases page](https://github.com/RoyalCoder-A/raspberry_netwrok_manager/releases) and try the installer on a Pi:

```sh
curl -fsSL https://raw.githubusercontent.com/RoyalCoder-A/raspberry_netwrok_manager/main/install.sh | sudo bash -s -- --update
```

### Versioning

- Backend: `workspace.package.version` in `backend/Cargo.toml`.
- App: `version: X.Y.Z+N` in `frontend/pubspec.yaml`, with the Android build number `N = X*10000 + Y*100 + Z`. So `1.0.0` → `+10000`, `1.2.3` → `+10203`. Android only accepts an update with a higher build number, so `release.sh` refuses a minor or patch of 100 or more.
- Both always carry the same version; `release.sh` sets them.

### Release assets

| File | Content |
|---|---|
| `rpi-netmgr-vX.Y.Z-linux-arm64.tar.gz` | `rpi-netmgr-server` (aarch64), `rpi-netmgr.service` and `VERSION` |
| `rpi-netmgr-app-vX.Y.Z.apk` | the release-signed Android app (ARM-only: `armeabi-v7a` and `arm64-v8a`) |
| `install.sh` | the installer as of this tag |
| `SHA256SUMS` | SHA-256 of the three files above |

`install.sh` downloads the tarball and `SHA256SUMS` and refuses to install if the checksum doesn't match.

## Recovering from a failed run

First look at what exists already:

```sh
git status
git log --oneline origin/main..HEAD          # local commits not pushed yet
git tag -l vX.Y.Z                            # local tag
git ls-remote --tags origin refs/tags/vX.Y.Z # tag on GitHub
gh release view vX.Y.Z                       # release on GitHub
```

- **Failed before publishing** (a check, a gate or a build failed, or you answered no): nothing was pushed. Fix the cause and run `scripts/release.sh X.Y.Z` again. If it already made the local "Release vX.Y.Z" commit, the re-run picks that commit up (as long as it is the only commit ahead of `origin/main`). To give up on the release instead, drop that commit with `git reset --hard origin/main` (this also discards any uncommitted changes).
- **The push failed** (the tag exists locally, nothing reached GitHub): `git tag -d vX.Y.Z`, fix the cause (network, permissions), then re-run.
- **The tag was pushed, but `gh release create` failed or the release is half-created** (for example an upload broke off). Either retry only the release, with the command the script printed (add `--notes-file <file>` instead of `--generate-notes` if you used one):
  ```sh
  gh release create vX.Y.Z dist/vX.Y.Z/* --repo RoyalCoder-A/raspberry_netwrok_manager --title vX.Y.Z --verify-tag --generate-notes
  ```
  or upload just the missing files to an existing release: `gh release upload vX.Y.Z dist/vX.Y.Z/<file> --clobber`. Or start over:
  ```sh
  gh release delete vX.Y.Z --yes      # only if a (partial) release exists
  git push --delete origin vX.Y.Z
  git tag -d vX.Y.Z
  scripts/release.sh X.Y.Z
  ```
  The "Release vX.Y.Z" commit is already on `origin/main`, so the re-run finds the versions set and makes no new commit.
- **A bad release was published**: don't reuse the version number once people may have installed it. Fix the problem and release the next patch version (`X.Y.Z+1`). If needed, delete the bad release with `gh release delete vX.Y.Z --yes` so `install.sh` no longer picks it as the latest.
