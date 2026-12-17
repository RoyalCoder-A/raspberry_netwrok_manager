# Free a Wi-Fi interface
**Date:** 2026-12-17 · **Rounds:** 2 · **Status:** Done

## What
On the dashboard, a Wi-Fi interface (e.g. `wlan0`) can be **freed** while the Pi stays connected over another real interface (`eth0`, `wlan1`, …). A freed interface disconnects and stays disconnected, also after a reboot. It is marked **Free** ("Reserved for later use"), ready for a future hotspot. **Use again**, or connecting it to a network through the picker, brings it back.

## How
- **Safety rule** (`backend/crates/core/src/wifi.rs`): only Wi-Fi interfaces can be freed. Another Wi-Fi/Ethernet interface must be `connected`, have a private IPv4 and not be free itself; otherwise the request gets 409 `conflict: no other connected interface`. The check and the save run under one lock, so two frees at the same moment can't both pass.
- **Free:** save the interface to the store, then turn NetworkManager's `Device.Autoconnect` off, then `Device.Disconnect()`.
- **Unfree:** turn autoconnect on first, then remove the interface from the store; NetworkManager reconnects to the best saved network. A connect on a free interface unfrees it first.
- **Persistence** (`backend/crates/core/src/free.rs`): `FreeStore` keeps the list in `FREE_IFACES_FILE` (default `/var/lib/rpi-netmgr/free-ifaces.json`, written atomically, mode 0600).
- **Reconciler** (`backend/crates/server/src/main.rs`): re-applies freed interfaces at startup (bounded to 15 s) and every 30 s. This covers a reboot, a NetworkManager restart and a replugged dongle. With an empty store it makes no NetworkManager calls.
- **API:**
  - HTTP: `POST /api/v1/wifi/{iface}/free` and `/unfree`, both returning `{"interface":…}`; `/network` reports `"free"`.
  - BLE: ops `free`/`unfree` with error code `conflict`. Results stay ≤ 512 B.
- **App:**
  - **Data layer:** `NetInterface.free`, client and Bluetooth calls (`api/pi_api_client.dart`, `ble/pi_link.dart`).
  - **Transport:** free/unfree over HTTP, or over Bluetooth when HTTP isn't available (`features/wifi/wifi_transport.dart`).
  - **Dashboard:** the Free action with a confirmation dialog, the Free badge and Use again (`features/dashboard/`). The auto-open picker ignores free interfaces.
  - **Recovery:** after freeing the interface the app was using, it re-reads the Pi's IP over Bluetooth and carries on.

## Changed files
- `backend/crates/core/src/{free.rs (new),wifi.rs,lib.rs,discovery.rs}` — store, free/unfree/reconcile, `Error::Conflict`
- `backend/crates/server/src/{net/nm.rs,net/mod.rs,routes.rs,error.rs,config.rs,main.rs}` — NetworkManager autoconnect/disconnect, routes, 409, config, reconciler
- `backend/crates/server/src/ble/wifi_cmd.rs` — BLE free/unfree
- `backend/README.md` — concept, API, config, manual checklist
- `frontend/lib/{models/network.dart,api/pi_api_client.dart,ble/pi_link.dart}` — data layer
- `frontend/lib/features/wifi/{wifi_transport.dart,network_picker_controller.dart}`, `frontend/lib/features/dashboard/{dashboard_controller.dart,dashboard_page.dart,interface_card.dart,free_dialog.dart (new)}` — UI

## How to use / test
- `cd backend && cargo fmt --check && cargo clippy --all-targets -- -D warnings`, plus `deploy/build-arm64.sh`; `cd frontend && flutter analyze`.
- Deploy: `backend/deploy/deploy.sh <user>@<host>`.
- On the dashboard, with `eth0` or `wlan1` connected: **Free** on `wlan0`, then confirm. The card shows **Free**. Reboot the Pi; it stays free. **Use again** reconnects it.
- Then follow the "Free interface checklist" in `backend/README.md`.

## Notes
- **Deviations:**
  - Interfaces that are free themselves don't count as the remaining link.
  - The startup reconcile is bounded to 15 s.
  - Free is hidden on `unavailable` interfaces.
  - The app tells conflict apart from busy by the 409 message text.
- **Not verified on hardware:** whether NetworkManager accepts the `Autoconnect` write and `Disconnect` under the service sandbox, persistence across a reboot, and the Bluetooth round trip. Today's test Pi (PI1) has only `wlan0` connected, so freeing it would be refused. Testing needs Ethernet or a second Wi-Fi dongle.
- After a NetworkManager restart, a freed interface may reconnect for up to 30 s before the reconciler frees it again.
- Out of scope: the hotspot itself, freeing Ethernet, and deleting saved networks.
- No automated tests (project rule).
