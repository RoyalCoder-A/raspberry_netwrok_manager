---
name: deploy-pi
description: Build the rpi-netmgr backend on this machine and deploy it to a Raspberry Pi over SSH (systemd service under /opt/rpi-netmgr), or roll it back. Load whenever the user asks to deploy, install, ship, update, redeploy or roll back the backend/server on the Pi.
---
# Skill: Deploy the backend to a Raspberry Pi

Builds `rpi-netmgr-server` for `linux/arm64` in Docker on this machine (the "source"), uploads it to the Pi, installs it as the `rpi-netmgr` systemd service and checks `GET /api/v1/health`. All logic is in `backend/deploy/deploy.sh`. Don't re-implement its steps by hand.

## 1. Ask for the target (always)

Use the **question tool** to ask for the Pi's **SSH user** and **host** (hostname or IPv4). **Never assume them**, even if they appear in docs, plans or earlier sessions. You may offer previously used values as options, but the user must pick or type them.
- User must match `^[a-z_][a-z0-9_-]*$`. Host: letters, digits, dots and hyphens only (no IPv6, no port). If the input doesn't match, ask again instead of "fixing" it.
- Ask whether it's a normal deploy or a **rollback** if the request is ambiguous.

## 2. Preflight (quick checks before running)

- Docker: `docker info >/dev/null 2>&1`. If it fails, tell the user to start Docker Desktop (`open -a Docker`), or start it yourself if they agree, and wait until `docker info` succeeds.
- `deploy.sh` checks the rest itself: SSH key login, `aarch64`, systemd.

## 3. Deploy

Run from the repo root (the first build can take several minutes; use a long timeout):
```sh
backend/deploy/deploy.sh <user>@<host>              # deploy
backend/deploy/deploy.sh <user>@<host> --rollback   # roll back to the previous release
```
Set `RPI_NETMGR_PORT=<port>` only if the Pi's `BIND_ADDR` uses a port other than 8080.

### Exit codes and what to do

| Code | Meaning | Action |
|---|---|---|
| 0 | Deployed and healthy | Report success, the release and the health JSON |
| 2 | Bad arguments / invalid user or host | Ask the user again |
| 3 | **One-time bootstrap needed** (helper missing, sudoers missing, or helper changed) | See step 4 |
| 4 | Preflight failed | See Troubleshooting |
| 5 | Build failed | Show the cargo error. Run `cd backend && cargo build` to reproduce |
| 6 | Upload failed | Check connectivity and disk space on the Pi (`df -h ~`) |
| 7 | Install/rollback failed on the Pi | The helper printed the journal and restored the previous release. Show the journal lines and diagnose |
| 8 | Health check failed | See Troubleshooting |

## 4. One-time bootstrap (exit code 3)

It needs the user's **sudo password**, so **you must not run it**. Ask the user to run the exact command that `deploy.sh` printed, **in their own terminal**:
```sh
ssh -t <user>@<host> 'sudo bash ~/rpi-netmgr-staging/pi-bootstrap.sh'
```
It installs the root-owned helper `/usr/local/sbin/rpi-netmgr-install`, `/etc/rpi-netmgr-deploy.conf` and a sudoers rule (`/etc/sudoers.d/rpi-netmgr`) that allows only that helper with exactly `""`, `--rollback` or `--version`. Then it performs the install. After they confirm it ran, re-run `deploy.sh` to verify (a redeploy is harmless).

## 5. BLE PIN (first install only)

On the very first install the helper creates `/etc/rpi-netmgr.env` with a random 8-digit PIN and prints `BLE_PIN (shown once): ########`. Relay it to the user **once**, and tell them to store it: the mobile app needs it. Don't write it to any file, doc, commit or memory. Later deploys never change it. The user can read it again with `ssh -t <user>@<host> sudo grep BLE_PIN /etc/rpi-netmgr.env`.

## Destination layout (on the Pi)

| Path | Owner / mode | Content |
|---|---|---|
| `~<user>/rpi-netmgr-staging/` | user, 0700 | Upload area: binary, unit, `pi-install.sh`, `pi-bootstrap.sh`, `SHA256SUMS` |
| `/opt/rpi-netmgr/releases/<UTC-timestamp>/rpi-netmgr-server` | root 0755 | Each deployed build (plus its unit file). The last 3 are kept. |
| `/opt/rpi-netmgr/current` | root symlink | → the active release dir, swapped atomically |
| `/etc/systemd/system/rpi-netmgr.service` | root 0644 | Unit with `ExecStart=/opt/rpi-netmgr/current/rpi-netmgr-server` |
| `/etc/rpi-netmgr.env` | root 0600 | `BLE_PIN=…` (+ optional settings). Created once, never overwritten. |
| `/usr/local/sbin/rpi-netmgr-install` | root 0755 | Install helper, the only thing sudoers allows |
| `/etc/rpi-netmgr-deploy.conf` | root 0644 | Records the staging dir path (set by bootstrap from `SUDO_USER`) |
| `/etc/sudoers.d/rpi-netmgr` | root 0440 | `<user> ALL=(root) NOPASSWD: /usr/local/sbin/rpi-netmgr-install ""`, `… --rollback`, `… --version` |

On the source machine, the build output is `backend/target/linux-arm64/release/rpi-netmgr-server`.

## Rollback

- **Automatic:** if any activation step fails (unit install, env file, `daemon-reload`, `enable`) or the new release doesn't stay active, the helper switches `current` and the unit back to the previous release and deletes the failed one. `deploy.sh` then exits 7.
- **Manual:** `backend/deploy/deploy.sh <user>@<host> --rollback` points `current` at the release before it and restarts the service. Each rollback goes one release further back. Only 3 releases are kept.

## Logs and status

```sh
ssh <user>@<host> systemctl status rpi-netmgr --no-pager
ssh <user>@<host> journalctl -u rpi-netmgr -n 100 --no-pager
ssh <user>@<host> ls -l /opt/rpi-netmgr/current /opt/rpi-netmgr/releases
curl http://<host>:8080/api/v1/health
```
`journalctl` without sudo needs the user in the `adm` or `systemd-journal` group. Otherwise ask the user to run it with `ssh -t … sudo journalctl …` themselves.

## Troubleshooting

- **Docker not running** (exit 4, "Docker daemon is not running"): start Docker Desktop (`open -a Docker`), wait for `docker info` to succeed, then retry.
- **SSH key missing / host key unknown** (exit 4, "cannot reach … or log in with an SSH key"): ask the user to run, in their own terminal, `ssh <user>@<host>` once (to accept the host key), then `ssh-copy-id <user>@<host>`. If they have no key, they create one first with `ssh-keygen -t ed25519`. Never handle their password yourself.
- **Not aarch64** (exit 4): the Pi runs a 32-bit OS. Only 64-bit Raspberry Pi OS / Debian is supported.
- **Health check failing** (exit 8): `deploy.sh` prints the journal tail. Common causes:
  - The service crashes because `BLE_PIN` is missing or invalid in `/etc/rpi-netmgr.env`.
  - `BIND_ADDR` uses another port: set `RPI_NETMGR_PORT`.
  - A firewall blocks port 8080.
  - The host resolves to a different IP from the Mac.

  Check `systemctl status rpi-netmgr` and `curl` on the Pi itself (`ssh <user>@<host> curl -s localhost:8080/api/v1/health`).
- **sudo asks for a password / "a password is required"**: the bootstrap hasn't run, or the user changed. Re-run the bootstrap (step 4).
- **Install fails with "checksum mismatch" or "not an ELF aarch64"**: the upload was corrupted or interrupted. Just re-run `deploy.sh`.
