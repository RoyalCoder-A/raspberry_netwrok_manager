# Pi dashboard and Wi-Fi management
**Date:** 2026-12-17 · **Rounds:** 2 · **Status:** Done

## What
**Manage** opens a dashboard for the Pi. The app connects over Bluetooth, asks for the PIN once (stored in secure storage after it's accepted), and reads the Pi's IP, port and an API token. From then on it uses the Pi's HTTP API. The dashboard shows the name, IP:port, status and version. Every Wi-Fi interface (e.g. `wlan0` and a USB dongle `wlan1`) gets its own card and can be switched to another network: one from the Pi's scan list, or the network the phone is on. If no Wi-Fi interface is connected, the network picker opens automatically. When the Pi has no IP, the same steps run over Bluetooth. A failed switch reverts to the previous network.

## How
- **Wi-Fi domain** — `backend/crates/core/src/wifi.rs`:
  - input checks for interface names, SSIDs and passwords;
  - `WifiBackend` trait;
  - `WifiService`: one operation per interface, a 30 s connect, then delete the new profile and re-activate the previous connection on failure.
- **API token** — `backend/crates/core/src/token.rs`: 256-bit random token in `/var/lib/rpi-netmgr/api-token` (0600), checked in constant time.
- **NetworkManager over D-Bus** — `backend/crates/server/src/net/nm.rs` (zbus, Linux only; no processes, so passwords never appear in argv):
  - a connect with a password always creates a new profile bound to the interface;
  - a connect to an open network never takes over a profile that is active on another interface.
- **HTTP** — `routes.rs`, `auth.rs`: Bearer token on everything except `/health`.
  - `GET /network`, `GET /wifi/{iface}/networks`, `POST /wifi/{iface}/connect` (202, runs in the background).
  - Errors: 400/401/404/409/503.
- **Bluetooth** — `ble/gatt.rs`, `ble/wifi_cmd.rs`: new PIN-gated characteristics:
  - Token;
  - WifiCommand (JSON commands, long writes reassembled);
  - WifiResult (pending/paged results, ≤ 512 B per page, kept per phone).
- **App:**
  - Bluetooth client: `lib/ble/pi_link.dart`.
  - HTTP client: `lib/api/pi_api_client.dart` (scan timeout 15 s, otherwise 5 s).
  - Secrets: `lib/data/pi_secrets.dart`.
  - Phone's SSID: `lib/net/phone_wifi.dart`.
  - Dashboard state machine: `lib/features/dashboard/` (online / noNetwork / unreachable / failed, plus a "NetworkManager isn't running" notice).
  - Network picker: `lib/features/wifi/` (HTTP or Bluetooth, polls for up to 45 s).

## Changed files
- `backend/crates/core/src/{wifi.rs,token.rs,lib.rs}`, `Cargo.toml` — domain logic, token, new error types
- `backend/crates/server/src/{net/*,auth.rs,routes.rs,state.rs,error.rs,config.rs,main.rs}` — NetworkManager adapter, HTTP API, auth, `API_TOKEN_FILE`
- `backend/crates/server/src/ble/{mod.rs,gatt.rs,wifi_cmd.rs}` — new Bluetooth characteristics
- `backend/deploy/rpi-netmgr.service` — `StateDirectory=rpi-netmgr` (0700), `After=NetworkManager.service`
- `backend/README.md` — HTTP API, token, Wi-Fi-over-Bluetooth contract, hardware checklist
- `frontend/lib/{models/network.dart,data/pi_secrets.dart,api/,net/,ble/pi_link.dart}` — data layer and Bluetooth client
- `frontend/lib/features/{dashboard,wifi}/*`, `pi_list/pi_list_page.dart`, `main.dart` — UI and wiring; `manage_pi_page.dart` and `coming_soon.dart` deleted
- `frontend/{pubspec.yaml,AndroidManifest.xml,Info.plist,README.md}` — packages (`http`, `flutter_secure_storage`, `network_info_plus`, `permission_handler`), cleartext HTTP, location and local-network permissions

## How to use / test
- `cd backend && cargo fmt --check && cargo clippy --all-targets -- -D warnings && cargo build`, plus `deploy/build-arm64.sh` for the Linux build
- `cd frontend && flutter analyze`
- Deploy with `backend/deploy/deploy.sh <user>@<host>`. The Pi needs NetworkManager (Raspberry Pi OS Bookworm or later).
- In the app: tap **Manage** on a Pi in range, enter the PIN (`sudo grep BLE_PIN /etc/rpi-netmgr.env`), then use **Change network** / **Connect** on a Wi-Fi card.

## Notes
- **Not verified on hardware:** NetworkManager D-Bus behavior (failure reasons, revert, profile reuse), Bluetooth long writes, bonding, MTU and ATT error codes, real network switches, and two Wi-Fi adapters at once. The checklist is in `backend/README.md`.
- **Accepted risk:** the API token travels over plain HTTP on the LAN.
- **iOS:** the "Use phone's network" shortcut stays hidden until the "Access WiFi Information" entitlement is added (needs a paid account; see `frontend/README.md`).
- **Deviations from the plan:**
  - `BleServices` has no `spawn` field (it uses `tokio::spawn`).
  - The scan timeout is 15 s, not 5 s.
  - When NetworkManager is down, the dashboard stays online and shows a notice.
  - The PIN dialog waits until the picker closes.
- **Known edge case:** a timeout during `AddAndActivateConnection` may leave an inactive profile. The next successful connect to the same SSID with a password on that interface cleans it up.
- **Tests removed after the feature (user decision):** the project no longer has automated tests (see the "No tests" rule in `AGENTS.md`). The validation rounds above ran against the then-existing tests; all tests were deleted afterwards and the verifier is now the quality gate.
- **Not done:** the scan path still checks twice that the interface exists (cheap; the optimizer withdrew this).
