# BLE IP discovery (backend)
**Request:** Backend setup: The backend will sit on a raspberry and talks to frontend over private ip. But first, frontend should find its IP. I want it to use bluetooth for this. So frontend can connect to it using bleutooth and backend tells its IP. Setup the backend to connect to bleutooth and answer to frontend request on when connected
**Status:** APPROVED

## Goal
The Pi backend advertises a BLE GATT service. A phone connects, unlocks it with a fixed PIN, and reads the Pi's private IPv4 + HTTP port so it can then talk to the REST API. Connected phones are told when the IP changes.

## Decisions / answered questions
- Q: Who may read the IP? → A: Only after a **fixed app-level PIN** (env `BLE_PIN`). The link must be encrypted (BLE "Just Works" bonding; phone shows a plain "Pair?" prompt). Mainline BlueZ has no fixed BLE passkey and the Pi is headless, so OS-level passkey pairing was rejected.
- Q: What is reported? → A: **Single best IP + port** (+ backend version).
- Q: IP change updates? → A: **Read + notify.**
- Q: Process model? → A: **Inside the server binary**, as a tokio task next to axum. BLE code compiles only on Linux, so `cargo build/test` keeps working on macOS.
- Lead decisions (no user input needed):
  - Stack: `bluer` crate (official BlueZ Rust bindings, D-Bus), Linux-only target dependency.
  - BLE notifications in BlueZ cannot be filtered per device. So the **notify characteristic carries no IP**. It only sends a change counter, and the app then re-reads the PIN-gated info characteristic.
  - Auth state is tracked per connected device address. It is cleared when the device disconnects, with a 30-min TTL as a backstop.
  - If no private IP is found, the info payload has `"ip": null` (it is not an error), so the app can show "Pi not on network yet".

## Approach
**GATT layout** (service UUID is also put in the advertisement, local name `BLE_DEVICE_NAME`):
| Characteristic | UUID | Props | Behavior |
|---|---|---|---|
| Service | `a31e6862-9a2c-4234-b5bc-523417029d07` | primary | — |
| Auth | `c995da7b-86ce-4f0a-ab3d-74b4ce7f0ce7` | write (encrypt-write) | App writes PIN as UTF-8. Correct PIN marks this device as authorized. Wrong PIN or lockout returns `NotAuthorized`. |
| Info | `7a1f3e51-1df0-4622-ad4b-8c678091a806` | read (encrypt-read) | Authorized device gets UTF-8 JSON `{"ip":"192.168.1.20","port":8080,"version":"0.1.0"}`. Unauthorized gets `NotAuthorized`. Honors the read `offset` (long reads at small MTU). |
| Changed | `6aca32c7-3df0-47be-80b1-e9451d2a4880` | notify | Sends a 4-byte LE `u32` counter, bumped whenever the computed info changes. |

**Core (`rpi-netmgr-core`)**, pure and unit-testable:
- `discovery`: `NetInfo { ip: Option<Ipv4Addr>, port: u16, version }`, serialized to JSON. `select_ip(candidates: &[(String /*iface*/, Ipv4Addr)], prefer_iface: Option<&str>) -> Option<Ipv4Addr>`:
  - RFC1918 addresses only (10/8, 172.16/12, 192.168/16).
  - Skip virtual interfaces (`lo`, `docker*`, `br-*`, `veth*`, `virbr*`).
  - If `prefer_iface` is set, only that interface is used. Otherwise wired (`eth*`, `en*`) ranks before wireless (`wlan*`, `wl*`), which ranks before others. Ties break by interface name, then IP, so the result is deterministic.
  - `current_net_info(bind_addr, prefer_iface)`: if `BIND_ADDR`'s IP is a specific (non-unspecified) IPv4, report it directly. Otherwise enumerate interfaces with the `if-addrs` crate (OS API, no shell) and call `select_ip`.
- `pin`: `PinGuard`:
  - Validates a configured PIN (6–16 ASCII digits).
  - Compares in constant time.
  - Per-device lockout: 5 failures → locked 60 s, doubling up to 15 min.
  - Global limit: max 20 failures per 5 min across all devices, so rotating random BLE addresses can't bypass it.
  - Time is injected (`Instant` passed in), so tests are deterministic.
  - Tracks authorized devices (keys are generic strings/bytes, not bluer types) with TTL; `revoke(device)` removes one.

**Server (`rpi-netmgr-server`)**:
- `config.rs` adds:
  - `BLE_ENABLED`: default `true` on Linux, `false` elsewhere. If enabled on non-Linux, log a warning and skip BLE.
  - `BLE_PIN`: required when BLE is enabled. Invalid or missing → startup error.
  - `BLE_DEVICE_NAME`: default `rpi-netmgr`.
  - `BLE_IFACE`: optional preferred network interface.
  - The PIN is never logged; `Debug` redacts it.
- `ble/` module (`#[cfg(target_os = "linux")]`):
  - Opens a bluer session, powers on the default adapter and sets it pairable.
  - Registers a `NoInputNoOutput` agent so Just Works bonding is accepted.
  - Registers the advertisement and the GATT application.
  - Polls `current_net_info` every 5 s. On change, it bumps the counter and notifies subscribers.
  - Watches adapter/device events and revokes auth when a device disconnects.
  - Runs as a spawned task. On error (no adapter, bluetoothd down) it logs and retries every 30 s. It never takes down the HTTP server. It stops on shutdown.
- `main.rs` spawns the BLE task when enabled.

## Work packages
### WP1 — Core: IP discovery + PIN guard
- Owns files: `backend/crates/core/src/lib.rs`, `backend/crates/core/src/discovery.rs` (new), `backend/crates/core/src/pin.rs` (new), `backend/crates/core/Cargo.toml`, `backend/Cargo.lock`
- Depends on: none
- Tasks: implement `NetInfo`, `select_ip`, `current_net_info`, `PinGuard` as described. Add `if-addrs` and `serde_json` via `cargo add`. Add new error variants to `Error` only if needed. If you add any, also tell the lead, because `server/src/error.rs` must stay exhaustive (WP2 owns it).
- Acceptance criteria:
  - [ ] AC1.1 `select_ip` unit tests cover: RFC1918 filtering (public, loopback and link-local excluded), virtual interfaces skipped, wired preferred over wireless, `prefer_iface` honored (including returning `None` when that interface has no private IP), deterministic tie-break, empty input → `None`.
  - [ ] AC1.2 `current_net_info` returns the bind IP when `BIND_ADDR` is a specific IPv4. It uses `select_ip` when the bind address is `0.0.0.0`.
  - [ ] AC1.3 `NetInfo` JSON matches `{"ip":"x.x.x.x"|null,"port":N,"version":"…"}` exactly (tested).
  - [ ] AC1.4 `PinGuard` tests: correct PIN authorizes; wrong PIN rejected; lockout after 5 failures and backoff doubling up to 15 min; global limit triggers across distinct devices; locked device rejected even with correct PIN; TTL expiry; `revoke` works; invalid PIN config (too short, non-digit) rejected.
  - [ ] AC1.5 PIN comparison is constant-time (no early-exit `==` on the secret).
  - [ ] AC1.6 Core has no HTTP or BlueZ dependencies.

### WP2 — Server: config + BLE GATT service
- Owns files: `backend/crates/server/Cargo.toml`, `backend/crates/server/src/config.rs`, `backend/crates/server/src/main.rs`, `backend/crates/server/src/error.rs` (only if WP1 adds variants), `backend/crates/server/src/ble/mod.rs` (new), `backend/crates/server/src/ble/gatt.rs` (new), `backend/crates/server/src/ble/agent.rs` (new). Takes over `backend/Cargo.lock` after WP1 is done.
- Depends on: WP1
- Tasks: add `bluer` (features needed for `bluetoothd`) as a `[target.'cfg(target_os = "linux")'.dependencies]` entry, plus `futures` if needed. Implement the config and the `ble` module as described. Wire it into `main.rs` with graceful shutdown.
- Acceptance criteria:
  - [ ] AC2.1 On macOS: `cargo fmt --check && cargo clippy --all-targets -- -D warnings && cargo test` pass.
  - [ ] AC2.2 On Linux: the same commands pass inside Docker (`rust` image + `libdbus-1-dev pkg-config`). If Docker is unavailable, report it explicitly as not run.
  - [ ] AC2.3 Config unit tests: defaults; `BLE_PIN` missing or invalid while enabled → error; `Debug` output does not contain the PIN.
  - [ ] AC2.4 GATT layout (UUIDs, flags `encrypt_write` on Auth, `encrypt_read` on Info, notify on Changed) matches the table above.
  - [ ] AC2.5 Info read: unauthorized → `NotAuthorized`; authorized → JSON from core; `offset` handled (offset > len → `InvalidOffset`).
  - [ ] AC2.6 Auth write goes through `PinGuard` keyed by device address, and the device is revoked on disconnect.
  - [ ] AC2.7 Changed characteristic notifies a counter (no IP data) when `NetInfo` changes, using a 5 s poll.
  - [ ] AC2.8 A BLE failure never stops the HTTP server: it is logged and retried every 30 s. The PIN never appears in logs.
  - [ ] AC2.9 Logic that can be tested without BlueZ (offset slicing, counter encoding, address → key) is in plain functions and unit-tested.

### WP3 — Pi deployment docs + systemd unit
- Owns files: `backend/deploy/rpi-netmgr.service` (new), `backend/README.md` (new)
- Depends on: none (can run in parallel with WP1)
- Tasks: document the Pi prerequisites (BlueZ ≥ 5.50 with `bluetoothd` running, `libdbus-1-dev`/`pkg-config` for building, D-Bus permissions or running as root), all env vars, build and run steps, the GATT contract table (for the future app), and how to test with the nRF Connect app. Write a systemd unit with `After=bluetooth.service`, `Wants=bluetooth.service` (not `Requires=`, so a bluetooth restart never stops the HTTP API — changed in review round 1, R1), `EnvironmentFile=/etc/rpi-netmgr.env`, and `Restart=on-failure`.
- Acceptance criteria:
  - [ ] AC3.1 README lists every env var with its default, and the GATT contract matches the plan table exactly.
  - [ ] AC3.2 The systemd unit has a valid shape (`[Unit]/[Service]/[Install]`) and does not hard-code the PIN.

## Out of scope
- Flutter app side (BLE scanning, PIN entry UI). It will be its own feature, using the contract in README.
- Configuring Wi-Fi over BLE, or changing the PIN at runtime.
- HTTP API authentication.
- Testing against real Bluetooth hardware (it needs a Pi). Validation is compile + unit tests + Linux build in Docker.

## Risks / notes
- BlueZ behavior (bonding with encrypt flags, the agent) can only be checked on real hardware. The README includes a manual nRF Connect test checklist.
- BLE random addresses rotate on phones. With bonding, BlueZ resolves them to the identity address, which keeps auth keyed correctly.
- Just Works bonding has no MITM protection. The app PIN keeps out casual readers, but an attacker who actively relays the connection during first pairing could capture the PIN. This is accepted for a LAN-IP disclosure.
- Docker daemon may not be running on the dev Mac. AC2.2 is then reported as not run.
