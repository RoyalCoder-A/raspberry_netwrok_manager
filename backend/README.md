# rpi-netmgr backend

Rust backend for the Raspberry Pi Network Manager. A single binary, `rpi-netmgr-server`, runs:

- **HTTP API** (axum) under `/api/v1`, listening on `BIND_ADDR`.
- **BLE IP discovery** (Linux only, via BlueZ/`bluer`): a GATT service that lets the mobile app find the Pi's private IPv4 address and HTTP port. Before the app can read them, it must unlock the service with a fixed PIN.

The BLE part runs as a background task next to the HTTP server. If Bluetooth is unavailable (no adapter, `bluetoothd` down), the error is logged and BLE retries every 30 s. The HTTP API keeps running.

Workspace layout:
- `crates/core` (`rpi-netmgr-core`): domain logic (IP selection, PIN guard). No HTTP or BlueZ dependencies.
- `crates/server` (`rpi-netmgr-server`): HTTP server, config and the Linux-only `ble` module.
- `deploy/rpi-netmgr.service`: systemd unit.
- `deploy/build-arm64.sh`, `deploy/deploy.sh`, `deploy/pi-install.sh`, `deploy/pi-bootstrap.sh`: build on the dev machine and deploy to a Pi (see [Deploy to a Pi](#deploy-to-a-pi)).

## Prerequisites (Raspberry Pi)

- Raspberry Pi OS / Debian (or another Linux) with a Bluetooth LE adapter.
- **BlueZ ≥ 5.50** with `bluetoothd` running:
  ```sh
  bluetoothctl --version          # must be >= 5.50
  systemctl status bluetooth      # must be active (running)
  sudo rfkill unblock bluetooth   # if the adapter is soft-blocked
  ```
- Build dependencies (only for a native Linux build; `deploy/build-arm64.sh` brings its own in Docker):
  ```sh
  sudo apt install build-essential pkg-config libdbus-1-dev
  ```
  plus a Rust toolchain (stable, edition 2024) from <https://rustup.rs>.
- **Permissions:** the server talks to `bluetoothd` over the system D-Bus to register the GATT application, the advertisement and a pairing agent. Either:
  - run it as **root** (this is what the provided systemd unit does), or
  - run it as a dedicated user in the `bluetooth` group. Debian/Raspberry Pi OS's `/etc/dbus-1/system.d/bluetooth.conf` allows that group to use `org.bluez`. Check your distro's policy file; if it doesn't allow the group, add a `<policy group="bluetooth">` block that allows `send_destination="org.bluez"`.

### Troubleshooting: phone can't re-pair after deleting its bond

If the phone "forgets" the Pi but the Pi still keeps the old bond, the new pairing fails. BlueZ's default `JustWorksRepairing = never` (in `/etc/bluetooth/main.conf`) rejects a Just Works re-pair for an already-bonded device, and the server's `NoInputNoOutput` agent can't confirm it either. Fix it with one of these:

- **One-off:** on the Pi, remove the stale bond, then pair again from the phone:
  ```sh
  bluetoothctl devices Paired         # find the phone's address
  bluetoothctl remove <phone-addr>
  ```
- **Permanent:** in `/etc/bluetooth/main.conf`, under `[General]`, set
  ```ini
  JustWorksRepairing = always
  ```
  then run `sudo systemctl restart bluetooth`. Trade-off: any nearby device can then replace an existing bond without confirmation. This is acceptable here because the app PIN still gates the IP.

## Build and run

```sh
cd backend
cargo build --release -p rpi-netmgr-server
# binary: target/release/rpi-netmgr-server

# run in the foreground (BLE needs root or bluetooth D-Bus permissions)
sudo BLE_PIN=123456 RUST_LOG=info ./target/release/rpi-netmgr-server

# development
cargo run -p rpi-netmgr-server
```

On macOS and other non-Linux systems, BLE code is not compiled and `BLE_ENABLED` defaults to `false`, so `cargo build` / `cargo test` work without BlueZ.

Checks:
```sh
cargo fmt --check && cargo clippy --all-targets -- -D warnings
cargo test
```

## Configuration (environment variables)

| Variable | Default | Description |
|---|---|---|
| `BIND_ADDR` | `0.0.0.0:8080` | HTTP listen address. Its port is the `port` reported over BLE. If the IP is a specific IPv4 (not `0.0.0.0`), that IP is reported as-is. |
| `RUST_LOG` | `rpi_netmgr_server=debug,tower_http=info` | `tracing` env-filter directive, e.g. `info` or `rpi_netmgr_server=trace`. |
| `BLE_ENABLED` | `true` on Linux, `false` elsewhere | Enables BLE IP discovery. Accepts only `true`/`false`/`1`/`0` (any case). Any other value, including an empty string, is a startup error. If set to `true` on a non-Linux system, a warning is logged and BLE is skipped; `BLE_PIN` is then not required. |
| `BLE_PIN` | *(none; required when BLE is enabled)* | App-level PIN, **6–16 ASCII digits**. Missing or invalid → the server refuses to start. It is never logged, and it is redacted in `Debug` output. |
| `BLE_DEVICE_NAME` | the Pi's hostname, else `rpi-netmgr` | BLE local name in the advertisement. When unset, the hostname is read from `/proc/sys/kernel/hostname` (file read, no command) and sanitized: trimmed, only ASCII letters, digits, `-`, `_` and `.` kept, cut to **20 bytes**. If the hostname can't be read or nothing is left, `rpi-netmgr` is used. An explicit value is used as given; it must not be empty or whitespace-only (startup error). Keep it at 20 bytes or less so it fits in the scan response. |
| `BLE_IFACE` | *(unset)* | Preferred network interface (e.g. `wlan0`). When set, **only** this interface is considered for the reported IP. An empty value counts as unset. |

`BLE_PIN`, `BLE_DEVICE_NAME` and `BLE_IFACE` are only read and checked when BLE is actually enabled on Linux.

## IP selection rules

The reported IP is computed when `BIND_ADDR` is unspecified (`0.0.0.0`). Interfaces are enumerated through the OS API (`if-addrs`, no shell commands):

1. Only **private RFC1918 IPv4** addresses: `10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`. Public, loopback and link-local addresses are ignored.
2. **Virtual interfaces are skipped:** `lo`, `docker*`, `br-*`, `veth*`, `virbr*`.
3. If `BLE_IFACE` is set, only that interface is used. If it has no private IPv4, the result is "no IP".
4. Otherwise, rank by type: **wired** (`eth*`, `en*`) before **wireless** (`wlan*`, `wl*`) before everything else.
5. Ties are broken by interface name, then by IP, so the result is deterministic.
6. If nothing matches, the payload has `"ip": null`. This is not an error: the app should show "Pi not on network yet".

If `BIND_ADDR` has a specific IPv4 (e.g. `192.168.1.20:8080`), that IP is reported directly.

The value is re-computed every 5 s. When it changes, connected subscribers get a notification.

## BLE GATT contract

The service UUID is also included in the advertisement, with local name `BLE_DEVICE_NAME` (by default the sanitized hostname, so several Pis can be told apart).

A 128-bit UUID plus flags leaves only about 8 bytes for the name in the advertising packet. BlueZ puts a longer local name in the **scan response**, which phones receive with active scanning (the default on Android and iOS). The derived name is capped at 20 bytes so it fits there. This still needs checking on real hardware with nRF Connect (see the checklist below).

| Characteristic | UUID | Props | Behavior |
|---|---|---|---|
| Service | `a31e6862-9a2c-4234-b5bc-523417029d07` | primary | — |
| Auth | `c995da7b-86ce-4f0a-ab3d-74b4ce7f0ce7` | write (encrypt-write) | App writes PIN as UTF-8. Correct PIN marks this device as authorized. Wrong PIN or lockout returns `NotAuthorized`. |
| Info | `7a1f3e51-1df0-4622-ad4b-8c678091a806` | read (encrypt-read) | Authorized device gets UTF-8 JSON `{"ip":"192.168.1.20","port":8080,"version":"0.1.0"}`. Unauthorized gets `NotAuthorized`. Honors the read `offset` (long reads at small MTU). |
| Changed | `6aca32c7-3df0-47be-80b1-e9451d2a4880` | notify | Sends a 4-byte LE `u32` counter, bumped whenever the computed info changes. |

Payload details:
- **Info** JSON has exactly these keys: `ip` (dotted IPv4 string, or `null` when no private IP is found), `port` (number), and `version` (backend version string). Example with no IP: `{"ip":null,"port":8080,"version":"0.1.0"}`.
- **Changed** carries **no IP data**, because BlueZ notifications go to every subscriber and can't be filtered per device. The value is a 4-byte little-endian `u32` counter (wraps around). Treat any notification as "re-read Info".
- **Encryption:** Auth and Info require an encrypted link. The first access triggers "Just Works" bonding: the phone shows a plain "Pair?" prompt with no passkey.

### Client flow (for the mobile app)

1. **Scan** for devices advertising the service UUID `a31e6862-9a2c-4234-b5bc-523417029d07`. The local name is the Pi's sanitized hostname (≤ 20 bytes), `rpi-netmgr` if the hostname is unusable, or `BLE_DEVICE_NAME` when set. Filter by the service UUID, not by the name.
2. **Connect** and discover services.
3. **Bond.** Accept the system pairing prompt (Just Works). On most platforms the first encrypted write triggers it automatically.
4. **Write the PIN** as UTF-8 bytes to **Auth** (`c995da7b-…`). A `NotAuthorized` error means the PIN is wrong or the device is locked out.
5. **Read Info** (`7a1f3e51-…`). Use a long read if the MTU is small. Parse the JSON. If `ip` is not null, use `http://<ip>:<port>/api/v1/…`.
6. **Subscribe** to **Changed** (`6aca32c7-…`).
7. **On each notification**, re-read Info and update the stored IP/port.

Authorization is tracked per device address. It is cleared when the device disconnects, and expires after 30 minutes as a backstop. After a reconnect, write the PIN again.

### Lockout behavior

- **Per device:** after **5** wrong PINs, the device is locked for **60 s**. Each later lockout doubles the duration, up to **15 min**. While locked, even the correct PIN is rejected with `NotAuthorized`.
- **Global:** at most **20** failed attempts per **5 minutes** across all devices. This stops attackers from bypassing the per-device limit by rotating random BLE addresses. When the global limit is hit, all PIN writes are rejected until the window passes.
- The PIN is compared in constant time.

### Security notes

Just Works bonding encrypts the link but has no MITM protection. The PIN keeps out casual readers. An attacker who actively relays the connection during the first pairing could capture the PIN. This is accepted, because the data protected is only the Pi's LAN IP.

## Manual test checklist (nRF Connect)

Requires a Pi with the server running and the nRF Connect app (Android or iOS).

- [ ] `journalctl -u rpi-netmgr -f` (or the foreground output) shows the BLE service registered and no PIN in the logs.
- [ ] In nRF Connect, **Scan**: a device named after the Pi's hostname (or your `BLE_DEVICE_NAME`; `rpi-netmgr` if the hostname is unusable) appears, advertising service `a31e6862-9a2c-4234-b5bc-523417029d07`. Check that the full name shows (it comes from the scan response when it doesn't fit in the advertising packet). With a hostname longer than 20 characters, the name is cut to the first 20 allowed characters.
- [ ] **Connect**: the service shows the Auth, Info and Changed characteristics with the UUIDs and properties from the table above.
- [ ] **Read Info before auth**: the phone pairs (accept the prompt), then the read fails with an authorization error.
- [ ] **Write a wrong PIN** to Auth (UTF-8 text): the write fails.
- [ ] **Write the correct PIN** to Auth: the write succeeds.
- [ ] **Read Info**: it returns JSON such as `{"ip":"192.168.1.20","port":8080,"version":"0.1.0"}`, and the IP matches `ip -4 addr` on the Pi.
- [ ] **Enable notifications** on Changed. Then change the Pi's IP (e.g. `sudo ip addr add 192.168.1.250/24 dev eth0` with `BLE_IFACE=eth0` after removing the old one, or unplug ethernet so Wi-Fi wins). Within about 5 s a 4-byte notification arrives. Re-reading Info shows the new IP.
- [ ] **Disconnect and reconnect**: reading Info fails again until the PIN is rewritten.
- [ ] **Forget device and re-pair**: delete the bond on the phone (system Bluetooth settings → forget `rpi-netmgr`), then connect again in nRF Connect. Pairing should fail with the default BlueZ config. After running `bluetoothctl remove <phone-addr>` on the Pi (or setting `JustWorksRepairing = always`, see Troubleshooting), pairing succeeds, and the PIN + Info read work again.
- [ ] **Lockout**: 5 wrong PINs in a row. Then the correct PIN is rejected for about 60 s, and is accepted after that.
- [ ] **No network**: disconnect all private networks. Info returns `"ip":null`.
- [ ] **Resilience**: `sudo systemctl restart bluetooth`. The HTTP API (`curl http://<pi-ip>:8080/api/v1/health`) keeps responding, and BLE comes back within about 30 s.

## Deploy to a Pi

The binary is built on the dev machine (the "source") and copied to the Pi over SSH. The Pi never compiles anything. Agents can do the whole flow with the `deploy-pi` skill (`.opencode/skills/deploy-pi/SKILL.md`).

Requirements:
- **Dev machine:** Docker Desktop running (the build runs in a `linux/arm64` `rust:1.100.1-trixie` container, which is native on Apple Silicon), `ssh`, `scp`, `curl`.
- **Pi:** 64-bit OS (`uname -m` = `aarch64`) with systemd, reachable over SSH with **key login** (`ssh-copy-id <user>@<host>` once).

```sh
backend/deploy/deploy.sh <user>@<host>              # build, upload, install, health check
backend/deploy/deploy.sh <user>@<host> --rollback   # switch to the previous release
backend/deploy/build-arm64.sh                       # build only
```

`build-arm64.sh` writes `backend/target/linux-arm64/release/rpi-netmgr-server` (aarch64 ELF). It never touches `target/release`. Cargo caches live in the Docker volumes `rpi-netmgr-cargo-registry` and `rpi-netmgr-cargo-git`.

**One-time bootstrap.** `sudo` on the Pi needs a password, so the first deploy stops with exit code 3 and prints a command. Run it in your own terminal:
```sh
ssh -t <user>@<host> 'sudo bash ~/rpi-netmgr-staging/pi-bootstrap.sh'
```
It installs a root-owned install helper and a sudoers rule that allows the user to run **only** that helper without a password, with exactly the arguments `""` (none), `--rollback` and `--version`. Then it performs the first install. After that, `deploy.sh` runs unattended. If `pi-install.sh` changes (version or content), `deploy.sh` asks for the bootstrap again. Trade-off: the SSH user can then replace the root-run backend without a password.

**First install only:** the helper creates `/etc/rpi-netmgr.env` with a random 8-digit `BLE_PIN` and prints `BLE_PIN (shown once): ########`. Write it down. Later deploys never touch the env file. To see it again: `sudo grep BLE_PIN /etc/rpi-netmgr.env`.

### Destination layout (on the Pi)

| Path | Owner / mode | Content |
|---|---|---|
| `~<user>/rpi-netmgr-staging/` | user, 0700 | Upload area: binary, unit, `pi-install.sh`, `pi-bootstrap.sh`, `SHA256SUMS` |
| `/opt/rpi-netmgr/releases/<UTC-timestamp>/` | root 0755 | One dir per deployed build: `rpi-netmgr-server` (0755) + its `rpi-netmgr.service`. The last 3 are kept. |
| `/opt/rpi-netmgr/current` | root symlink | → the active release dir, swapped atomically |
| `/etc/systemd/system/rpi-netmgr.service` | root 0644 | Unit with `ExecStart=/opt/rpi-netmgr/current/rpi-netmgr-server` |
| `/etc/rpi-netmgr.env` | root 0600 | `BLE_PIN=…` and other settings. Created once, never overwritten. |
| `/usr/local/sbin/rpi-netmgr-install` | root 0755 | Install helper (`deploy/pi-install.sh`), the only thing sudoers allows |
| `/etc/rpi-netmgr-deploy.conf` | root 0644 | `STAGING_DIR=…`, set by the bootstrap from `SUDO_USER` |
| `/etc/sudoers.d/rpi-netmgr` | root 0440 | `<user> ALL=(root) NOPASSWD: /usr/local/sbin/rpi-netmgr-install "", … --rollback, … --version` |

### What the helper does

Install (no arguments):
1. Reads the staging dir from `/etc/rpi-netmgr-deploy.conf` only. It takes no paths from arguments or the environment.
2. Copies the staged files to a root-only temp dir, checks them against `SHA256SUMS`, and checks that the binary is an ELF aarch64 executable.
3. Creates a new release dir, swaps `current` and installs the unit.
4. Runs `daemon-reload`, `enable` and `restart`.
5. Waits until the unit stays `active` for 5 s. If that fails, or any earlier step from the `current` swap on fails (unit install, env file, `daemon-reload`, `enable`), it does the following and exits non-zero:
   - prints the journal tail
   - switches back to the previous release, including that release's unit
   - deletes the failed release
6. Prunes old releases. It keeps the newest 3, and always keeps `current` and the release before it.

`--rollback` points `current` at the release before it and restarts the service.

### `deploy.sh` exit codes

| Code | Meaning |
|---|---|
| 0 | Deployed (or rolled back) and `GET /api/v1/health` returned `"name":"rpi-netmgr"` |
| 2 | Usage error or invalid user/host |
| 3 | One-time bootstrap needed: run the printed command |
| 4 | Preflight failed: Docker not running, SSH key login failed, not aarch64 or not systemd |
| 5 | Build failed |
| 6 | Upload failed |
| 7 | Install or rollback failed on the Pi (the helper printed the journal and restored the previous release) |
| 8 | Health check failed after about 20 s (journal tail printed) |

The health check uses port 8080; set `RPI_NETMGR_PORT` if you changed `BIND_ADDR`.

### Operating it

```sh
ssh <user>@<host> systemctl status rpi-netmgr
ssh <user>@<host> journalctl -u rpi-netmgr -n 100 --no-pager   # use sudo if the user isn't in adm/systemd-journal
ssh <user>@<host> ls -l /opt/rpi-netmgr/current /opt/rpi-netmgr/releases
```

## Manual install (without `deploy.sh`)

Same layout as above, done by hand on the Pi:

```sh
# 1. Binary, as a release
ts=$(date -u +%Y%m%dT%H%M%SZ)
sudo install -d -m 0755 /opt/rpi-netmgr/releases/$ts
sudo install -m 0755 rpi-netmgr-server /opt/rpi-netmgr/releases/$ts/rpi-netmgr-server
sudo install -m 0644 rpi-netmgr.service /opt/rpi-netmgr/releases/$ts/rpi-netmgr.service
sudo ln -sfn /opt/rpi-netmgr/releases/$ts /opt/rpi-netmgr/current

# 2. Environment file: root-owned, mode 0600 (it contains the PIN)
sudo install -m 0600 -o root -g root /dev/null /etc/rpi-netmgr.env
sudoedit /etc/rpi-netmgr.env
```

Example `/etc/rpi-netmgr.env`:
```sh
BIND_ADDR=0.0.0.0:8080
RUST_LOG=info
BLE_ENABLED=true
BLE_PIN=<6-16 digits>
# Unset → the Pi's hostname (sanitized, max 20 bytes). Set to override:
# BLE_DEVICE_NAME=garage-pi
# BLE_IFACE=wlan0
```

```sh
# 3. Unit
sudo install -m 0644 rpi-netmgr.service /etc/systemd/system/rpi-netmgr.service
sudo systemctl daemon-reload
sudo systemctl enable --now rpi-netmgr

# 4. Check
systemctl status rpi-netmgr
journalctl -u rpi-netmgr -f
```

The unit starts after `bluetooth.service` and `network-online.target`, and pulls in `bluetooth.service` with `Wants=` (not `Requires=`). Stopping or restarting bluetooth therefore doesn't stop the server: the HTTP API keeps running and the BLE task reconnects within about 30 s. The unit restarts on failure. The PIN lives only in `/etc/rpi-netmgr.env`.

Hardening (see comments in the file): the service runs as root, because the BlueZ D-Bus policy needs it. It has **no capabilities** (`CapabilityBoundingSet=` and `AmbientCapabilities=` are empty), plus `PrivateDevices`, `MemoryDenyWriteExecute`, `ProtectSystem=full` and others. D-Bus and network access still work. When privileged network tooling is added to the server, the capability set must be widened (e.g. `CAP_NET_ADMIN`).
