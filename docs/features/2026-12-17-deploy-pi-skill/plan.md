# Deploy backend to Raspberry Pi (skill)
**Request:** "for deploying, build it on the source then move it on the pi, also make it an skill, so agent ask for PI user and host, then it deploys. Write down the destination directory as well"
**Status:** APPROVED

## Goal
A repeatable deploy: cross-build `rpi-netmgr-server` on the dev Mac (the "source"), copy it to the Pi over SSH and run it as a systemd service. Package it as an agent skill (`deploy-pi`) that asks for the Pi's SSH user and host, then deploys. Destination paths are documented in the skill and the README.

## Decisions / answered questions
- Q: Where does the build happen? → A: On the source machine. A `linux/arm64` Docker container (`rust` on Debian **trixie**, matching the Pi's Debian 13 / glibc 2.41) runs natively on Apple Silicon, so there's no emulation. It installs `libdbus-1-dev pkg-config` for `bluer`. Docker Desktop must be running.
- Q: Root on the Pi (sudo needs a password)? → A: **One-time bootstrap.** The user runs one interactive `ssh -t … sudo` command. It installs a root-owned helper and a sudoers rule that allows **only that helper** without a password. After that, deploys are fully automated. Accepted trade-off: the SSH user can replace the root-run backend binary and unit without a password.
- Q: Destination? → A: `/opt/rpi-netmgr` (root-owned) with release history and rollback.
- Q: BLE PIN? → A: Generated on first install only: a random 8-digit PIN written to the root-only env file and shown once. Later deploys never touch the env file.
- Facts checked on the test Pi (`armin@192.168.0.233`, hostname `PI1`): Pi 3B, aarch64/arm64, Debian 13 trixie, BlueZ 5.82, `libdbus-1-3` installed, `hci0` present, `bluetooth.service` active, sudo needs a password.

## Destination layout (on the Pi)
| Path | Owner / mode | Content |
|---|---|---|
| `~<user>/rpi-netmgr-staging/` | user | Upload area: binary, unit, helper, bootstrap script, `SHA256SUMS` |
| `/opt/rpi-netmgr/releases/<UTC-timestamp>/rpi-netmgr-server` | root 0755 | Each deployed build. The last 3 are kept. |
| `/opt/rpi-netmgr/current` | root symlink | → the active release dir, swapped atomically |
| `/etc/systemd/system/rpi-netmgr.service` | root 0644 | Unit with `ExecStart=/opt/rpi-netmgr/current/rpi-netmgr-server` |
| `/etc/rpi-netmgr.env` | root 0600 | `BLE_PIN=…` (+ optional settings). Created once, never overwritten. |
| `/usr/local/sbin/rpi-netmgr-install` | root 0755 | Install helper (the only thing sudoers allows) |
| `/etc/rpi-netmgr-deploy.conf` | root 0644 | Records the staging dir path (set by bootstrap from `SUDO_USER`) |
| `/etc/sudoers.d/rpi-netmgr` | root 0440 | `<user> ALL=(root) NOPASSWD: /usr/local/sbin/rpi-netmgr-install ""`, `… --rollback`, `… --version` (exact args only) |

## Approach
**Mac side**, `backend/deploy/deploy.sh <user>@<host> [--rollback]`:
1. Preflight:
   - Docker daemon is up, else tell the user to start Docker Desktop.
   - `ssh -o BatchMode=yes` works, else print `ssh-copy-id` instructions.
   - The remote is `aarch64` with systemd.
2. Build: `backend/deploy/build-arm64.sh`.
   - Runs `docker run --platform linux/arm64 rust:<pinned>-trixie`.
   - Cargo registry and git caches go in named volumes. `CARGO_TARGET_DIR=target/linux-arm64` keeps the Mac's `target/release` untouched.
   - `cargo build --release --locked -p rpi-netmgr-server` writes `backend/target/linux-arm64/release/rpi-netmgr-server`.
3. Upload: the binary, `rpi-netmgr.service`, `pi-install.sh` and `pi-bootstrap.sh` go to the staging dir, along with `SHA256SUMS`.
4. If the helper is missing on the Pi, or its `--version` differs from the local one: stop with exit code 3 and print the exact bootstrap command: `ssh -t <user>@<host> 'sudo bash ~/rpi-netmgr-staging/pi-bootstrap.sh'`.
5. Otherwise run `ssh <user>@<host> sudo -n /usr/local/sbin/rpi-netmgr-install`. If a PIN line appears in its output, pass it through.
6. Health check from the Mac: `curl http://<host>:8080/api/v1/health` must return `name == "rpi-netmgr"`, with retries for about 20 s. On failure, print `journalctl -u rpi-netmgr -n 50` output (read through ssh). That needs no sudo if the user is in `adm`/`systemd-journal`; otherwise the helper prints it.

**Pi side**, `pi-install.sh` (installed as `/usr/local/sbin/rpi-netmgr-install`, run as root, `set -euo pipefail`):
- It reads the staging dir **only** from `/etc/rpi-netmgr-deploy.conf` and takes no paths from arguments.
- Install:
  1. Verify `SHA256SUMS`.
  2. Check the binary is an ELF aarch64 executable using its magic bytes.
  3. Copy it to a new release dir (root:root 0755) and swap `current` atomically (`ln -sfn` into a temp link, then `mv -T`).
  4. Install the unit (0644).
  5. If `/etc/rpi-netmgr.env` is missing, create it 0600 with a random 8-digit PIN from `/dev/urandom`, and print `BLE_PIN (shown once): ########`.
  6. `daemon-reload`, `enable`, `restart`.
  7. Wait until it's `is-active`. If it fails, roll `current` back to the previous release, restart, print the journal tail and exit non-zero.
  8. Prune to the last 3 releases.
- `--rollback`: point `current` at the previous release and restart.
- `--version`: print the helper version.

**Pi side**, `pi-bootstrap.sh` (run once by the user with sudo, idempotent): installs the helper from staging and writes `/etc/rpi-netmgr-deploy.conf` (staging = `SUDO_USER`'s home + `/rpi-netmgr-staging`). It also creates `/opt/rpi-netmgr` and writes the sudoers drop-in with exact-argument rules, checked with `visudo -cf` before moving it into place. Then it runs the first install.

**Skill**, `.opencode/skills/deploy-pi/SKILL.md`:
- When to use the skill.
- **Ask the user for the Pi SSH user and host.** Don't assume them; you may suggest the last known values.
- Preflight steps, then run `deploy.sh`, then handle the bootstrap exit code by asking the user to run the printed command in their own terminal (it needs their sudo password).
- Report the PIN once if it was generated.
- The destination layout table, rollback and logs commands, and troubleshooting: Docker not running, SSH key missing, health check failing.

## Work packages
### WP1 — Deploy scripts, unit, docs, skill
- Owns files: `backend/deploy/build-arm64.sh` (new), `backend/deploy/deploy.sh` (new), `backend/deploy/pi-install.sh` (new), `backend/deploy/pi-bootstrap.sh` (new), `backend/deploy/rpi-netmgr.service`, `backend/README.md` (deploy section), `.opencode/skills/deploy-pi/SKILL.md` (new)
- Depends on: none
- Acceptance criteria:
  - [ ] AC1.1 `shellcheck` passes on all 4 scripts (installed via brew if missing), and they all use `set -euo pipefail`. User and host values are validated: user matches `^[a-z_][a-z0-9_-]*$`, host matches hostname/IPv4 characters only. They're always quoted, and nothing is interpolated into remote shell strings unescaped.
  - [ ] AC1.2 `build-arm64.sh` produces an `aarch64` ELF at `backend/target/linux-arm64/release/rpi-netmgr-server` (checked with `file`) and doesn't touch `backend/target/release`.
  - [ ] AC1.3 The helper takes no path from argv or the environment. The sudoers rule allows only `""`, `--rollback` and `--version`, and passes `visudo -cf`. The env file is never overwritten, and the PIN is never written to logs or files other than the env file.
  - [ ] AC1.4 The unit's `ExecStart` is `/opt/rpi-netmgr/current/rpi-netmgr-server`. The hardening is unchanged, and `systemd-analyze verify` passes (in a Linux container).
  - [ ] AC1.5 A failed start rolls back to the previous release automatically. `--rollback` works, and only the last 3 releases are kept.
  - [ ] AC1.6 The skill asks for user and host, documents the destination layout, the bootstrap step, rollback and logs. The README has a matching "Deploy to a Pi" section.
  - [ ] AC1.7 Backend `cargo fmt --check && cargo clippy --all-targets -- -D warnings && cargo test` is still green (no Rust changes expected).

### Lead step — real deployment (after validators PASS)
- Run the skill against `armin@192.168.0.233`. The user runs the one-time bootstrap command. Verify the health endpoint from the Mac and that `rpi-netmgr` advertises over BLE, by scanning from the Android phone with the app or nRF Connect.

## Out of scope
- CI/CD, multiple Pis at once, non-arm64 Pis (32-bit OS), a non-root service user.

## Risks / notes
- The bootstrap gives passwordless sudo to one helper, and that helper installs a binary the user supplied. This is effectively root for that user (accepted).
- The first Docker build downloads the Rust image and crates, which is slow. Later builds use the cached volumes.
