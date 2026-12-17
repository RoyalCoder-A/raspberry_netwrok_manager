# Free a Wi-Fi interface
**Request:** If PI is connected over other interfaces (not virtual) like eth0 or wlan1, other wlans like wlan0 can be freed to be used by like hotspot (later, out of this scope)
**Status:** APPROVED

## Goal
From the dashboard, the user can **free** a Wi-Fi interface (e.g. `wlan0`) while the Pi stays connected over another real interface (`eth0`, `wlan1`, …). A freed interface is disconnected, doesn't reconnect by itself (even after a reboot), and is marked as free, so a later feature (hotspot) can use it. **Use again** brings it back.

## Decisions / answered questions
- Q: What does "free" do? → A: Disconnect the interface and block autoconnect. NetworkManager keeps managing it, and saved Wi-Fi profiles stay.
- Q: Survive a reboot? → A: Yes. The freed interfaces are stored in the backend's state dir and re-applied at startup, and again whenever the interface reappears (e.g. a USB dongle is plugged back in, or NetworkManager restarts).
- Q: When is freeing allowed? → A: Only for Wi-Fi interfaces, and only if at least one **other** Wi-Fi or Ethernet interface (NetworkManager lists no virtual ones) is `connected` with a private (RFC1918) IPv4. Otherwise the backend refuses with **409**.
- Q: Undo, and over BLE too? → A: A **Use again** button (re-enables autoconnect). Connecting the interface to a network through the picker also unfrees it. Free and unfree work over HTTP **and** as BLE commands.

## Approach

### Backend
**Core** (`rpi-netmgr-core`):
- **`FreeStore`**, new `free.rs`: the set of freed interface names, persisted as JSON at `free_ifaces_file`.
  - Written atomically (temp file 0600, then rename; parent dir 0700), like `token.rs`.
  - A missing file is an empty set. A corrupt file is logged and treated as empty.
  - Names are validated with `validate_iface_name`.
- **`WifiBackend`** gains:
  - `set_autoconnect(iface, bool)`
  - `disconnect(iface)`, a no-op if already disconnected
- **`WifiService`** holds an optional `FreeStore` and gains:
  - `free(iface) -> InterfaceStatus`. Order of checks:
    1. Validate the name.
    2. Must be a Wi-Fi interface (404).
    3. Must not have a connect in progress (`Busy`, 409).
    4. Safety rule: another Wi-Fi/Ethernet interface must be `connected` with an RFC1918 IPv4, else `Error::Conflict` (409, message "no other connected interface").
    5. Persist, then `set_autoconnect(false)`, then `disconnect`.

    Freeing an already free interface is idempotent and returns 200.
  - `unfree(iface) -> InterfaceStatus`: validate, must be Wi-Fi (404), remove from the store, then `set_autoconnect(true)`. NetworkManager then reconnects to the best saved profile by itself. Idempotent.
  - `start_connect` on a free interface unfrees it first (remove from the store and turn autoconnect back on), then connects as before.
  - `reconcile_free()`: for every stored interface that is present, make sure autoconnect is off and the interface is disconnected. Absent interfaces stay in the store. It is safe to run repeatedly.
  - `interfaces()` adds `"free": bool` to each `InterfaceStatus`.
- `Error::Conflict(String)` (→ 409). `discovery::is_rfc1918` becomes `pub`.

**Server:**
- **NetworkManager adapter** (`net/nm.rs`):
  - `set_autoconnect` writes the `Device.Autoconnect` property.
  - `disconnect` calls `Device.Disconnect()`; "not active" counts as success.
  - The non-Linux stub returns `Unavailable`.
- **Config:** `FREE_IFACES_FILE` (default `/var/lib/rpi-netmgr/free-ifaces.json`, inside the existing `StateDirectory`).
- **Startup:** `main.rs` loads the store, runs `reconcile_free()` once, then runs a background reconciler every 30 s. This covers a dongle being replugged, NetworkManager restarting, or someone turning autoconnect back on. Failures are logged at warn and never stop the server.

**HTTP API** (Bearer):

| Method / path | Response |
|---|---|
| `POST /api/v1/wifi/{iface}/free` | 200 `{"interface":{…InterfaceStatus}}`. 404 for an unknown or non-Wi-Fi interface. 409 when busy or when no other interface is connected. 503 when NetworkManager is down. |
| `POST /api/v1/wifi/{iface}/unfree` | 200 `{"interface":{…}}`. 404, 503. |
| `GET /api/v1/network` | Each interface also has `"free": bool`. |

**BLE:** new WifiCommand ops `{"op":"free","iface"}` and `{"op":"unfree","iface"}`. The result is `{"op","ok":true,"page":0,"pages":1,"data":{"interface":{…}}}`. Error codes as today, plus `conflict`. Status data also includes `free`.

### App
- **Data layer:**
  - `NetInterface.free` (bool; missing means `false`, for older backends).
  - `PiApiClient.free/unfree(iface)` returning `NetInterface`. 409 maps to `busy` or a new `conflict` kind, using the server's error message.
  - `PiLink.wifiFree/wifiUnfree(iface)`.
- **`WifiTransport`** gains `free`/`unfree`, with both HTTP and BLE implementations.
- **Dashboard:**
  - **Card for a connected or disconnected Wi-Fi interface:** a **Free** action, only shown when the client-side safety rule passes (it mirrors the backend; the backend stays authoritative). It opens a confirmation dialog: "Free wlan0? It will disconnect and stay disconnected until you use it again." If the freed interface carries the IP the app uses, the dialog also says the app will reconnect over the other interface.
  - **Card for a free interface:** a **Free** badge, the text "Reserved for later use", and a **Use again** button. **Change network** stays available and unfrees on connect.
  - **Auto-open picker:** free interfaces are ignored. If the only disconnected Wi-Fi interfaces are free, nothing auto-opens.
  - **After free/unfree:** reload. If the HTTP request fails because the freed interface carried the app's path, use the existing fallback: re-read Info over BLE, then rebuild the client.
  - **Errors:** 409 conflict shows "Connect another interface first." Busy shows the existing message.

## Work packages
Order: **A:** WP1 ∥ WP4, then **B:** WP2 ∥ WP3 ∥ WP5.

### WP1: Core: FreeStore, WifiService free/unfree/reconcile
- Owns files: `backend/crates/core/src/free.rs` (new), `backend/crates/core/src/wifi.rs`, `backend/crates/core/src/lib.rs`, `backend/crates/core/src/discovery.rs`
- Depends on: none
- Acceptance criteria:
  - [ ] AC1.1 `free` performs the checks in the order given in Approach (name → Wi-Fi → busy → safety rule), then persists, sets autoconnect off and disconnects. Repeated calls are idempotent.
  - [ ] AC1.2 The safety rule counts only *other* Wi-Fi/Ethernet interfaces that are `connected` with an RFC1918 IPv4. Without one, the result is `Error::Conflict`.
  - [ ] AC1.3 `unfree` removes the interface from the store and turns autoconnect back on. `start_connect` on a free interface unfrees it before connecting.
  - [ ] AC1.4 `FreeStore`:
    - atomic 0600 write, 0700 parent dir;
    - a missing or corrupt file means an empty set (corrupt is logged);
    - names are validated.
  - [ ] AC1.5 `reconcile_free` only touches stored interfaces that are present, and is safe to run repeatedly. `interfaces()` reports `free`.
  - [ ] AC1.6 `cargo fmt --check` and `clippy -D warnings` pass.

### WP2: Server: NetworkManager, HTTP routes, config, reconciler
- Owns files: `backend/crates/server/src/net/nm.rs`, `backend/crates/server/src/net/mod.rs`, `backend/crates/server/src/routes.rs`, `backend/crates/server/src/error.rs`, `backend/crates/server/src/state.rs`, `backend/crates/server/src/config.rs`, `backend/crates/server/src/main.rs`
- Depends on: WP1
- Acceptance criteria:
  - [ ] AC2.1 The NetworkManager adapter implements `set_autoconnect` (writes the `Device.Autoconnect` property) and `disconnect` (calls `Device.Disconnect`, idempotent) over D-Bus only, with no processes. The stub returns `Unavailable`.
  - [ ] AC2.2 `POST /wifi/{iface}/free` and `/unfree` are behind the Bearer token, return the JSON shapes in the plan, and map errors to 404/409/503. `/network` includes `free`.
  - [ ] AC2.3 `FREE_IFACES_FILE` is configurable, with the documented default. Startup runs one reconcile plus a 30 s background reconcile that stops on shutdown; reconcile failures are only logged.
  - [ ] AC2.4 macOS fmt/clippy pass, and the Linux arm64 clippy and `deploy/build-arm64.sh` pass.

### WP3: BLE free/unfree + backend README
- Owns files: `backend/crates/server/src/ble/wifi_cmd.rs`, `backend/crates/server/src/ble/mod.rs`, `backend/crates/server/src/ble/gatt.rs` (only if needed), `backend/README.md`
- Depends on: WP1
- Acceptance criteria:
  - [ ] AC3.1 `free` and `unfree` ops parse, execute through `WifiService`, and return `{"data":{"interface":…}}`. Errors map to the existing codes plus `conflict`. Pages stay ≤ 512 B.
  - [ ] AC3.2 The README documents:
    - the free concept and the safety rule;
    - the HTTP endpoints, the BLE ops and `free` in status;
    - `FREE_IFACES_FILE` and that freed state persists;
    - a manual checklist: free wlan0 with eth0/wlan1 up; reboot and confirm it stays free; Use again; the refusal when wlan0 is the only connected interface.
  - [ ] AC3.3 macOS fmt/clippy and Linux arm64 clippy pass.

### WP4: App data layer: model, HTTP client, BLE link
- Owns files: `frontend/lib/models/network.dart`, `frontend/lib/api/pi_api_client.dart`, `frontend/lib/ble/pi_link.dart`
- Depends on: none (codes against this plan's contract)
- Acceptance criteria:
  - [ ] AC4.1 `NetInterface.free` is parsed; a missing value means `false`.
  - [ ] AC4.2 `PiApiClient.free/unfree` call the endpoints and return `NetInterface`. 409 gives a distinguishable conflict (not reachable vs busy), using the server's message.
  - [ ] AC4.3 `PiLink.wifiFree/wifiUnfree` send the BLE ops and parse `data.interface`. The remote `conflict` code is exposed.
  - [ ] AC4.4 `flutter analyze` is clean.

### WP5: App UI: transport, dashboard and card actions
- Owns files: `frontend/lib/features/wifi/wifi_transport.dart`, `frontend/lib/features/dashboard/dashboard_controller.dart`, `frontend/lib/features/dashboard/dashboard_page.dart`, `frontend/lib/features/dashboard/interface_card.dart`, `frontend/lib/features/dashboard/free_dialog.dart` (new), `frontend/lib/features/wifi/network_picker_controller.dart` (added during implementation, for the new `conflict` error text only)
- Depends on: WP4
- Acceptance criteria:
  - [ ] AC5.1 The Free action shows only on Wi-Fi cards that aren't free, and only when another Wi-Fi/Ethernet interface is connected with a private IPv4. It asks for confirmation (with the extra note when the freed interface carries the app's IP) and calls free over HTTP, or over BLE when HTTP isn't available.
  - [ ] AC5.2 A free card shows the Free badge, "Reserved for later use" and **Use again**, which calls unfree and reloads. Change network stays available.
  - [ ] AC5.3 The auto-open picker ignores free interfaces.
  - [ ] AC5.4 After freeing the interface that carried the app's IP, the dashboard recovers through the BLE Info re-read and shows the new IP. Errors show the conflict and busy messages.
  - [ ] AC5.5 `flutter analyze` is clean.

## Out of scope
- The hotspot itself, and handing the interface to hostapd (unmanaged mode).
- Freeing Ethernet interfaces.
- Deleting saved Wi-Fi profiles.

## Risks / notes
- **No tests** (project rule). The verifier traces each AC through the code.
- NetworkManager's `Device.Autoconnect` is a runtime property and resets after a reboot or NetworkManager restart. The store plus the reconcile at startup and every 30 s covers that. In the worst case, a freed interface reconnects for up to 30 s after NetworkManager restarts.
- If the freed interface carried the phone's HTTP path, the free response may be lost. The app treats that as unreachable and re-reads the IP over BLE.
- Not verifiable here: NetworkManager behavior on the Pi, and reboot persistence. Both are covered by the README checklist.
