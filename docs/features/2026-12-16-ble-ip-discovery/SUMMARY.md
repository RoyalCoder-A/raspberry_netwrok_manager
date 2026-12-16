# BLE IP discovery (backend)
**Date:** 2026-12-16 · **Rounds:** 2 · **Status:** Done

## What
The Pi backend advertises a Bluetooth LE service (`rpi-netmgr`). A phone connects, pairs (a plain "Pair?" prompt), writes a fixed PIN, and then reads the Pi's private IPv4 address, HTTP port and backend version as JSON. Phones that subscribe get a "changed" notification whenever the IP changes, and then read it again.

## How
- **IP selection** (`backend/crates/core/src/discovery.rs`):
  - Only private IPv4 addresses; virtual interfaces skipped; wired before Wi-Fi.
  - Optional `BLE_IFACE` override; a specific `BIND_ADDR` IP wins.
  - `ip: null` when the Pi has no private address.
- **PIN check** (`backend/crates/core/src/pin.rs`):
  - Fixed 6–16 digit PIN, compared in constant time.
  - Per-device lockout: 5 failures → 60 s, doubling up to 15 min.
  - Global limit of 20 failures per 5 min across all devices.
  - Authorization lasts 30 min at most.
- **Bluetooth service** (`backend/crates/server/src/ble/`):
  - Built on the `bluer` crate, compiled on Linux only.
  - Auth (encrypted write), Info (encrypted read, PIN-gated, long reads supported) and Changed (notify; carries only a counter, never the IP).
  - Authorization is revoked when the phone disconnects.
  - IP polled every 5 s.
  - Runs as a task inside the server. A Bluetooth failure is logged and retried every 30 s and never stops the HTTP API.
- **Config** (`backend/crates/server/src/config.rs`): `BLE_ENABLED`, `BLE_PIN` (redacted, never logged), `BLE_DEVICE_NAME`, `BLE_IFACE`.
- **Deployment** (`backend/deploy/rpi-netmgr.service`): systemd unit with `Wants=bluetooth.service`, no extra privileges, and the PIN read from `/etc/rpi-netmgr.env`.

## Changed files
- `backend/Cargo.toml` — serde and serde_json shared at workspace level
- `backend/crates/core/{Cargo.toml,src/lib.rs,src/discovery.rs,src/pin.rs}` — IP selection and PIN check
- `backend/crates/server/Cargo.toml` — Linux-only `bluer` and `futures` dependencies
- `backend/crates/server/src/config.rs` — Bluetooth settings
- `backend/crates/server/src/main.rs` — starts and stops the Bluetooth task
- `backend/crates/server/src/ble/{mod.rs,gatt.rs,agent.rs}` — the Bluetooth service, pairing agent and plain helper functions
- `backend/README.md` — Pi setup, settings, Bluetooth contract for the app, troubleshooting, nRF Connect checklist
- `backend/deploy/rpi-netmgr.service` — systemd unit

## How to use / test
- `cd backend && cargo fmt --check && cargo clippy --all-targets -- -D warnings && cargo test` (core 26 tests, server 23)
- On the Pi: install `libdbus-1-dev pkg-config`, then `cargo build --release -p rpi-netmgr-server`. Put `BLE_PIN=<digits>` in `/etc/rpi-netmgr.env` (mode 0600) and install the unit (see README).
- On the phone: use nRF Connect and follow the README checklist (pair → write PIN to Auth → read Info → subscribe to Changed).

## Notes
- Verified: macOS and Linux (Docker) fmt/clippy/tests; a Linux run without Bluetooth (HTTP keeps working, retry, clean shutdown); `systemd-analyze verify` on the unit.
- **Not verified:** real Bluetooth hardware. Pairing, the encrypted characteristics and the hardened unit still need a test on the Pi.
- Change from the plan: the unit uses `Wants=` instead of `Requires=` (R1), so a Bluetooth restart doesn't stop the HTTP API.
- Known limitation: the simple "Pair?" pairing has no protection against someone intercepting the first pairing. Re-pairing after a phone forgets the Pi needs `bluetoothctl remove` or `JustWorksRepairing = always` (see README).
- Deferred: the Flutter side, a contract for which is in `backend/README.md`.
