# Deploy backend to Raspberry Pi (skill)
**Date:** 2026-12-17 · **Rounds:** 2 · **Status:** Done

## What
One command, or the `deploy-pi` agent skill, builds `rpi-netmgr-server` on the dev machine and deploys it to a Pi over SSH as the `rpi-netmgr` systemd service. It checks health afterwards, rolls back automatically if the new build fails, and supports manual rollback. The skill always asks for the Pi's SSH user and host. A one-time sudo bootstrap means later deploys need no password.

## How
- **Build on the source machine** (`backend/deploy/build-arm64.sh`): Docker `linux/arm64` with `rust:1.100.1-trixie` plus `libdbus-1-dev`. It runs natively on Apple Silicon and matches the Pi's Debian 13 / glibc 2.41. Output goes to `backend/target/linux-arm64/release/`, and cargo caches live in named volumes.
- **Orchestrator** (`backend/deploy/deploy.sh <user>@<host> [--rollback]`):
  - validates its inputs;
  - runs the preflight checks: Docker, SSH key, aarch64, systemd;
  - builds, then uploads with `SHA256SUMS` over a single reused SSH connection;
  - runs the helper with `sudo -n`;
  - checks `/api/v1/health`.
  - Exit codes 0–8 are documented.
- **Root helper** (`backend/deploy/pi-install.sh` → `/usr/local/sbin/rpi-netmgr-install`):
  - takes no paths from its arguments or the environment;
  - verifies checksums and that the file is an aarch64 ELF;
  - installs to timestamped releases and swaps `current` atomically;
  - creates the env file once with a random 8-digit PIN, shown once;
  - any failed step rolls back, and only 3 releases are kept;
  - its lock is in root-only `/run/rpi-netmgr`.
- **Bootstrap** (`backend/deploy/pi-bootstrap.sh`): the user runs it once with sudo. It installs the helper and a sudoers rule that allows only that helper with exactly `""`, `--rollback` or `--version` (checked with `visudo`).
- **Skill** (`.opencode/skills/deploy-pi/SKILL.md`): asks for user and host, runs `deploy.sh`, handles each exit code, leaves the bootstrap to the user, and documents the layout, logs and troubleshooting.

## Destination layout (Pi)
- `/opt/rpi-netmgr/releases/<UTC-timestamp>/`: each deployed build (binary + unit), the last 3 kept
- `/opt/rpi-netmgr/current`: symlink to the active release
- `/etc/systemd/system/rpi-netmgr.service`: unit, `ExecStart=/opt/rpi-netmgr/current/rpi-netmgr-server`
- `/etc/rpi-netmgr.env`: root 0600, PIN and settings, never overwritten
- `/usr/local/sbin/rpi-netmgr-install`, `/etc/rpi-netmgr-deploy.conf`, `/etc/sudoers.d/rpi-netmgr`: helper and its config
- `~<user>/rpi-netmgr-staging/`: upload area

## Changed files
- `backend/deploy/{build-arm64.sh,deploy.sh,pi-install.sh,pi-bootstrap.sh}`: new scripts
- `backend/deploy/rpi-netmgr.service`: new `ExecStart` path, hardening unchanged
- `backend/README.md`: "Deploy to a Pi" section, manual install updated to the `/opt` layout
- `.opencode/skills/deploy-pi/SKILL.md`: new skill

## How to use / test
- `backend/deploy/deploy.sh armin@192.168.0.233` (or ask the agent to "deploy the backend to the Pi")
- `backend/deploy/deploy.sh armin@192.168.0.233 --rollback`
- `curl http://192.168.0.233:8080/api/v1/health`

## Notes
- **Verified on the real Pi** (PI1, Pi 3B, Debian 13):
  - the bootstrap and the first install;
  - a redeploy that exited 0, with health returning `{"name":"rpi-netmgr","version":"0.1.0"}`;
  - the service is enabled at boot;
  - the BLE service is ready and advertising `rpi-netmgr` with IP 192.168.0.233.
- **Pi-side tests:** 67 tests run in a Debian container with systemd stubbed, plus an end-to-end test against an sshd container.
- **Pi gotcha:** the Bluetooth adapter shipped soft-blocked by rfkill (`PowerState: off-blocked`). The user unblocked it once with `echo 0 | sudo tee /sys/class/rfkill/rfkill0/soft`. This isn't covered in the skill's troubleshooting yet.
- **Accepted trade-off:** the SSH user can replace the root-run binary without a password, through the helper.
- **Re-bootstrap:** changing `pi-install.sh` means running the bootstrap again; `deploy.sh` detects that and exits 3.
