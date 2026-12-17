# Pi dashboard and Wi-Fi management
**Request:** PI management: When clicking on manage, a dashboard should open that shows the pi, it's ip and status. From the dashboard page on, the app will talk to pi backend using ip and port. Also if the PI is not connected to any network (wlan) it will ask to connect to a new network, or the network mobile is already connected. And on the dashboard, we can change the connection of lan as well, so it connects to another network
**Follow-up note (user):** If it has multiple wlans, like a dongle, every each of them should be manageable separately.
**Status:** APPROVED

## Goal
Tapping **Manage** opens a dashboard for that Pi. The app connects over BLE, unlocks with the PIN (asked once, stored securely), reads the Pi's IP, port and an API token, and from then on talks to the Pi's HTTP API. The dashboard shows the Pi, its IP and status, plus every network interface. Each Wi-Fi interface (`wlan0`, a USB dongle `wlan1`, …) can be switched to another network on its own. If a Wi-Fi interface isn't connected, or the Pi has no network at all, the app asks to connect it: to a network from the Pi's scan list, or to the network the phone is on. When the Pi has no IP, this runs over BLE.

## Decisions / answered questions
- Q: How does Manage get the IP? → A: BLE + PIN. The PIN is asked on first Manage and stored in secure storage (only after a successful auth). Then BLE Info gives IP and port.
- Q: HTTP auth? → A: The Pi generates a random 256-bit API token, persisted with mode 0600. A new PIN-gated, encrypted BLE characteristic hands it to the app. Every `/api/v1` route except `/health` requires `Authorization: Bearer <token>`.
- Q: Provisioning without network? → A: Over BLE, through new PIN-gated, encrypted command/result characteristics. With an IP, the same operations go over HTTP.
- Q: "Change lan"? → A: Switch the Wi-Fi network. Ethernet is shown read-only.
- Q: Network stack? → A: NetworkManager (Raspberry Pi OS Bookworm or later), driven over the **system D-Bus**. No `nmcli` process, so no user input ever lands in argv or a shell, and no password shows up in `/proc/*/cmdline`.
- Q: Phone's network? → A: `network_info_plus` reads the phone's SSID. It is offered as a "Use phone's network" shortcut, hidden when the SSID can't be read. The user always types the password.
- Q: Failed switch? → A: Try for up to 30 s. On failure, re-activate the previous connection on that interface and report the error.
- Q: Multiple WLANs? → A: Everything is per interface: status, scan, connect, operation state, the revert, and the UI cards.

## Approach

### Backend
**Core (`rpi-netmgr-core`)**: no HTTP, no D-Bus.
- `wifi.rs` holds the following.
  - Types:
    - `Interface {name, kind: Wifi|Ethernet, state: Connected|Connecting|Disconnected|Unavailable, ssid, signal (0–100), ipv4}`
    - `WifiNetwork {ssid, signal, secure, in_use}`
    - `Operation {state: Connecting|Succeeded|Failed, ssid, error: Option<ConnectErrorCode>, reverted: bool}`
    - `ConnectErrorCode = wrong_password | not_found | timeout | failed`
  - Validation:
    - Interface name: `^[a-zA-Z0-9_-]{1,15}$`, and it must be one of the Wi-Fi interfaces the backend reports.
    - SSID: 1–32 bytes UTF-8, no control characters.
    - Password: `None` for open networks; otherwise 8–63 printable ASCII or exactly 64 hex characters.
  - `WifiBackend` trait (async, object-safe via boxed futures):
    - `interfaces()`
    - `scan(iface)`: request a rescan, then list
    - `active_connection(iface) -> Option<ConnRef>`
    - `connect(iface, ssid, password, timeout) -> Result<ConnRef (+ created: bool), ConnectErrorCode>`
    - `activate(iface, ConnRef)`
    - `delete(ConnRef)`
  - `WifiService`:
    - wraps `Arc<dyn WifiBackend>` and a per-interface `Operation` map;
    - `start_connect(iface, req)` validates the request, rejects it if that interface already has a `Connecting` operation (`Error::Busy`), records `Connecting` and returns the future that runs the switch;
    - the switch: remember the previous connection → connect (30 s) → on failure delete the profile only if this operation created it, then re-activate the previous connection → record `Succeeded`/`Failed{error, reverted}`;
    - scan helpers: dedupe by SSID (keep the strongest), drop hidden/empty SSIDs, sort by signal.
  - Fully unit-tested with a fake backend.
- `token.rs`: `ApiToken`.
  - `load_or_create(path)`: 32 bytes from the OS RNG, hex-encoded, file created 0600 atomically, regenerated if invalid.
  - Constant-time `verify(&str)`; `Debug` is redacted.
- `Error` gains `Busy(String)` → 409, `Unavailable(String)` → 503 and `Unauthorized` → 401.

**Server**
- `net/nm.rs` (Linux only): a `WifiBackend` on NetworkManager over D-Bus (`zbus`, tokio).
  - Devices of type Wi-Fi and Ethernet; for each, the active access point's SSID and strength, and the IPv4 from `Ip4Config`.
  - `RequestScan` + `GetAllAccessPoints`.
  - Connect: reuse the existing profile for that SSID (update its PSK), or `AddAndActivateConnection` with an interface-bound profile. Wait for `Activated`, or map `StateReason` to an error code (`NO_SECRETS`/`SUPPLICANT_*` → `wrong_password`, AP not found → `not_found`).
  - NetworkManager not running → `Unavailable`. On other platforms a stub returns `Unavailable`.
- `auth.rs`: axum middleware with a constant-time bearer check; 401 `{"error":"unauthorized"}`.
- `config.rs`: `API_TOKEN_FILE` (default `/var/lib/rpi-netmgr/api-token`).
- `state.rs`: `AppState {wifi: Arc<WifiService>, token: Arc<ApiToken>, bind_addr, ble_iface}`.
- `main.rs`: builds the state, spawns connect futures on tokio, and passes `BleServices` to BLE.
- systemd unit: `StateDirectory=rpi-netmgr`, `StateDirectoryMode=0700`. NetworkManager's polkit already allows root over D-Bus, so no new capabilities are needed.

**HTTP API** (`/api/v1`, Bearer required except `/health`)

| Method / path | Response |
|---|---|
| `GET /health` | unchanged, no auth |
| `GET /network` | `{"hostname","version","primary_ip","port","interfaces":[{"name","kind":"wifi"\|"ethernet","state","ssid","signal","ipv4","operation":null\|{"state","ssid","error","reverted"}}]}` |
| `GET /wifi/{iface}/networks` | `{"networks":[{"ssid","signal","secure","in_use"}]}` (404 unknown or not Wi-Fi) |
| `POST /wifi/{iface}/connect` `{"ssid","password"\|null}` | **202** `{"operation":{…connecting}}`; 400 invalid; 404 unknown iface; 409 busy. The switch runs in the background; the client polls `GET /network`. |

Responses never contain passwords, and passwords are never logged.

**BLE additions** (same service; all encrypted and PIN-gated like Info):

| Char | Props | Behavior |
|---|---|---|
| Token `…` (new UUID) | read | API token, UTF-8 |
| WifiCommand (new UUID) | write (encrypt-write, offset writes reassembled per device, max 512 B) | JSON `{"op":"status"}` · `{"op":"scan","iface"}` · `{"op":"connect","iface","ssid","password"}` · `{"op":"page","page":n}` |
| WifiResult (new UUID) | read (encrypt-read, long read) | Result of this device's last command, ≤ 512 B: `{"op","ok":true,"page","pages","data"}` or `{"op","ok":false,"error"}`. Status data has the same interface shape as `/network`; scan data has the same network shape, paged. |

Command state is kept per BLE device and cleared on disconnect, the same as auth.

### Frontend
- **Packages:** `http`, `flutter_secure_storage`, `network_info_plus`, `permission_handler`.
- **`PiSecrets`** (secure storage, keyed by Pi id): PIN and API token.
- **`PiApiClient`:**
  - HTTP calls to `http://ip:port/api/v1` with the Bearer token;
  - typed models in `models/network.dart`;
  - typed errors: `unauthorized`, `busy`, `notFound`, `invalid`, `unreachable` (timeout or socket error);
  - 5 s timeouts.
- **`PiLink`** (BLE GATT client, flutter_blue_plus behind a platform seam):
  - `connect`, `authenticate(pin)` (wrong PIN or lockout → `PiAuthRejected`);
  - `readInfo`, `readToken`, `onChanged`;
  - Wi-Fi `status` / `scan` (reads all pages) / `connect`;
  - requests MTU 517 on Android; long reads and writes;
  - `disconnect`.
- **`PhoneWifi`:** current SSID, or `null`. Strips the quotes Android adds. Asks for location permission only when the network picker opens. iOS also needs the "Access WiFi Information" entitlement (paid account). It is **not** added to the project; a README note explains how. Without it the shortcut is hidden.
- **Dashboard** (`features/dashboard/`), driven by a controller state machine: `connecting` → `needsPin` (dialog) → `authorizing` → `loading`. Then one of:
  - `online`: HTTP works;
  - `noNetwork`: BLE Info `ip == null`, so management goes over BLE;
  - `unreachable`: the Pi has an IP but the phone can't reach it, so the dashboard shows the IP and falls back to BLE;
  - `failed`: BLE failed, with a retry.

  Behavior:
  - On 401 it re-reads the token over BLE once.
  - The BLE link stays open while the dashboard is visible. A Changed notification → re-read Info → update IP → reload.
  - Shows: header (name, IP:port, status badge, version); one card per Wi-Fi interface (SSID, signal, IP, operation state, **Change network**); Ethernet rows read-only.
  - A disconnected Wi-Fi interface shows a "Not connected: Connect" prompt.
  - If **no** Wi-Fi interface is connected, the picker opens automatically once, for the first disconnected Wi-Fi interface.
- **Network picker** (`features/wifi/`):
  - per interface, over a `WifiTransport` (HTTP or BLE implementation);
  - "Use phone's network (SSID)" shortcut on top, then the scan list (signal, lock icon, "Connected" for `in_use`), pull to refresh;
  - password dialog (validated like the backend; skipped for open networks);
  - after the request: a progress view that polls status every 2 s, for at most 45 s. On success the dashboard reloads. If the Pi moved to a network the phone can't reach, the dashboard re-reads the IP over BLE. On failure it shows the error and whether the Pi reverted.
- **Pi list:** **Manage** opens the dashboard. On return: wait for `discovery.idle()`, reload, rescan (same pattern as Add Pi). `ManagePiPage` is deleted.
- **Platform:**
  - Android: `ACCESS_FINE_LOCATION` without `maxSdkVersion`, `usesCleartextTraffic="true"` (LAN IPs can't be listed in a network security config).
  - iOS: `NSAllowsLocalNetworking`, `NSLocalNetworkUsageDescription`, `NSLocationWhenInUseUsageDescription`.

## Work packages
Order: **A:** WP1 ∥ WP4 → **B:** WP2 ∥ WP3 ∥ WP5 → **C:** WP6.

### WP1: Core: Wi-Fi domain, service, API token
- Owns files: `backend/crates/core/src/wifi.rs` (new), `backend/crates/core/src/token.rs` (new), `backend/crates/core/src/lib.rs`, `backend/crates/core/Cargo.toml`
- Depends on: none
- Tasks: types, validation, `WifiBackend` trait, `WifiService` (per-interface operations, switch with revert, scan normalization), `ApiToken`, new `Error` variants; unit tests with a fake backend.
- Acceptance criteria:
  - [ ] AC1.1 Validation accepts or rejects interface names, SSIDs (0/1/32/33 bytes, control characters) and passwords (7/8/63/64-hex/64-non-hex/non-ASCII) as specified; tests cover each boundary.
  - [ ] AC1.2 `start_connect` on an interface that already has a `Connecting` operation returns `Error::Busy`; a different interface proceeds independently (test).
  - [ ] AC1.3 A failed connect deletes the profile only when it was created by the operation, re-activates the previous connection and records `Failed{error, reverted:true}`; with no previous connection, `reverted:false` (tests).
  - [ ] AC1.4 Scan normalization dedupes by SSID (strongest wins), drops empty SSIDs and sorts by signal (test).
  - [ ] AC1.5 `ApiToken::load_or_create` creates a 64-hex-char file with mode 0600, reuses a valid one, replaces an invalid one; `verify` is constant-time; `Debug` doesn't print the token (tests use a temp dir).
  - [ ] AC1.6 `cargo fmt --check`, `clippy -D warnings` and `cargo test` pass.

### WP2: Server: NetworkManager adapter, HTTP API, auth, config, unit
- Owns files: `backend/crates/server/src/net/mod.rs` (new), `backend/crates/server/src/net/nm.rs` (new), `backend/crates/server/src/auth.rs` (new), `backend/crates/server/src/routes.rs`, `backend/crates/server/src/state.rs`, `backend/crates/server/src/error.rs`, `backend/crates/server/src/config.rs`, `backend/crates/server/src/main.rs`, `backend/crates/server/Cargo.toml`, `backend/deploy/rpi-netmgr.service`
- Depends on: WP1
- Contract with WP3: `main.rs` calls `ble::run(ble_config, bind_addr, BleServices { wifi: Arc<WifiService>, token: Arc<ApiToken>, spawn: <fn to spawn connect futures> }, stop)`. `BleServices` is defined by WP3 in `ble/mod.rs`. WP2 may temporarily assume this exact shape.
- Tasks: D-Bus NetworkManager backend (Linux; stub elsewhere), the routes in the table above, Bearer middleware, `API_TOKEN_FILE`, state wiring, error mapping (401/409/503), unit `StateDirectory`.
- Acceptance criteria:
  - [ ] AC2.1 Every `/api/v1` route except `/health` returns 401 without the header or with a wrong token, and works with the correct token (router tests with a fake `WifiBackend`).
  - [ ] AC2.2 `GET /network`, `GET /wifi/{iface}/networks` and `POST /wifi/{iface}/connect` match the JSON shapes in the plan; connect returns 202, then `GET /network` shows the operation on that interface only (tests).
  - [ ] AC2.3 400 on invalid SSID or password, 404 on an unknown or non-Wi-Fi interface, 409 on busy, 503 when the backend is `Unavailable` (tests).
  - [ ] AC2.4 No password in any response, log line or `Debug` output (test: a request with a password, then check the response and `Debug` of the request type).
  - [ ] AC2.5 The NetworkManager adapter spawns no processes and builds D-Bus calls only from validated values; it compiles on Linux (`cargo check --target aarch64-unknown-linux-gnu` or the Docker build from `deploy/build-arm64.sh`) and on macOS.
  - [ ] AC2.6 The unit has `StateDirectory=rpi-netmgr` and `StateDirectoryMode=0700`; `systemd-analyze verify` passes if available.
  - [ ] AC2.7 fmt, clippy and tests pass.

### WP3: Server BLE: Token, WifiCommand, WifiResult + backend README
- Owns files: `backend/crates/server/src/ble/mod.rs`, `backend/crates/server/src/ble/gatt.rs`, `backend/README.md`
- Depends on: WP1 (in parallel with WP2, via the `BleServices` contract above)
- Tasks:
  - three new characteristics with new random UUIDs;
  - per-device command buffer (offset-write reassembly, max 512 B) and per-device result, cleared on disconnect or revoke;
  - command parser and result paging as plain, platform-independent functions with unit tests;
  - README: HTTP API section, auth and token, new BLE characteristics, the Wi-Fi flow, NetworkManager prerequisite, manual hardware checklist additions.
- Acceptance criteria:
  - [ ] AC3.1 Token, WifiCommand and WifiResult reject unauthorized devices (`NotAuthorized`), like Info.
  - [ ] AC3.2 Command parsing handles status, scan, connect and page; rejects unknown ops, invalid JSON and payloads over 512 B (tests).
  - [ ] AC3.3 Reassembly: offset 0 resets the buffer; offset == length appends; any other offset → `InvalidOffset`; the command runs once the buffer parses as a complete JSON object (tests).
  - [ ] AC3.4 Paging: every page serializes to ≤ 512 B, even for 32-byte SSIDs that need escaping; together the pages hold every item exactly once (tests).
  - [ ] AC3.5 Per-device result isolation: device A can't read device B's result (test on the plain state struct).
  - [ ] AC3.6 README documents the new UUIDs, JSON shapes, HTTP endpoints, the token file, and that the token travels over plain HTTP on the LAN (accepted risk).
  - [ ] AC3.7 fmt, clippy and tests pass, and the Linux build compiles.

### WP4: Frontend data layer + platform config
- Owns files: `frontend/pubspec.yaml`, `frontend/pubspec.lock`, `frontend/lib/models/network.dart` (new), `frontend/lib/data/pi_secrets.dart` (new), `frontend/lib/api/pi_api_client.dart` (new), `frontend/lib/net/phone_wifi.dart` (new), `frontend/android/app/src/main/AndroidManifest.xml`, `frontend/ios/Runner/Info.plist`, `frontend/README.md`, tests `frontend/test/models/network_test.dart`, `frontend/test/data/pi_secrets_test.dart`, `frontend/test/api/pi_api_client_test.dart`, `frontend/test/net/phone_wifi_test.dart` (new)
- Depends on: none (codes against the JSON contract in this plan)
- Tasks:
  - models (`NetworkStatus`, `NetInterface`, `WifiNetwork`, `WifiOperation`, `PiInfo {ip?, port, version}`) with strict `fromJson`;
  - client-side Wi-Fi validation matching the backend;
  - `PiSecrets` (interface + secure-storage implementation);
  - `PiApiClient` (interface + `http` implementation with an injectable `http.Client`);
  - `PhoneWifi` (interface + implementation);
  - manifest and plist changes; README note on the iOS entitlement.
- Acceptance criteria:
  - [ ] AC4.1 Model parsing accepts the plan's JSON and throws `FormatException` on wrong types (tests).
  - [ ] AC4.2 `PiApiClient` sends `Authorization: Bearer`, URL-encodes the interface, maps 401/404/409/400/503/timeout/socket errors to typed errors (tests with `MockClient`).
  - [ ] AC4.3 `PiSecrets` stores, reads and deletes the PIN and token per Pi id (tests with a fake storage).
  - [ ] AC4.4 `PhoneWifi` strips the quotes Android adds and returns `null` for `<unknown ssid>`, empty values, denied permission and errors (tests).
  - [ ] AC4.5 `flutter analyze` is clean and `flutter test` passes.

### WP5: Frontend BLE link
- Owns files: `frontend/lib/ble/pi_link.dart` (new), `frontend/test/ble/pi_link_test.dart` (new)
- Depends on: WP4 (models)
- Tasks: `PiLink` interface + flutter_blue_plus implementation behind a testable `GattPlatform` seam, following the contract above and in `backend/README.md` (connect, discover, bond via first encrypted write, Auth, Info, Token, WifiCommand/WifiResult incl. paging, Changed subscription, MTU, disconnect). Never logs the PIN, token or password.
- Acceptance criteria:
  - [ ] AC5.1 `authenticate` maps an auth write failure to `PiAuthRejected` and other failures to `PiLinkError` (tests).
  - [ ] AC5.2 `scan` reads all pages and concatenates them; `{"ok":false}` maps to a typed error (tests).
  - [ ] AC5.3 `readInfo` parses `ip: null`; `onChanged` emits per notification; `disconnect` cancels subscriptions (tests).
  - [ ] AC5.4 `flutter analyze` is clean and `flutter test` passes.

### WP6: Frontend dashboard + network picker + wiring
- Owns files: `frontend/lib/features/dashboard/dashboard_controller.dart`, `frontend/lib/features/dashboard/dashboard_page.dart`, `frontend/lib/features/dashboard/interface_card.dart`, `frontend/lib/features/wifi/wifi_transport.dart`, `frontend/lib/features/wifi/network_picker_controller.dart`, `frontend/lib/features/wifi/network_picker_page.dart`, `frontend/lib/features/wifi/password_dialog.dart`, `frontend/lib/features/dashboard/pin_dialog.dart` (all new), `frontend/lib/features/pi_list/pi_list_page.dart`, `frontend/lib/main.dart`, `frontend/lib/features/manage_pi/manage_pi_page.dart` (delete), `frontend/test/features/fakes.dart`, new tests under `frontend/test/features/` (`dashboard_*_test.dart`, `network_picker_*_test.dart`), `frontend/test/widget_test.dart`, `frontend/test/features/pi_list_page_test.dart`
- Depends on: WP4, WP5
- Tasks: everything in "Frontend → Dashboard / Network picker / Pi list" above, using the Keel design system widgets.
- Acceptance criteria:
  - [ ] AC6.1 Manage opens the dashboard. Without a stored PIN, the PIN dialog shows; a wrong PIN shows an error and keeps the dialog; a correct PIN is stored only after auth succeeds (tests).
  - [ ] AC6.2 The dashboard shows name, IP:port, status (`online`/`noNetwork`/`unreachable`/`failed`) and one card per Wi-Fi interface plus read-only Ethernet rows (tests with fakes and two Wi-Fi interfaces).
  - [ ] AC6.3 When no Wi-Fi interface is connected, the picker opens automatically once for the first disconnected Wi-Fi interface; with `ip == null`, it uses the BLE transport (tests).
  - [ ] AC6.4 The picker shows the phone's SSID shortcut only when `PhoneWifi` returns one, lists scan results, asks for a password only for secure networks, and shows progress, success and failure (with "reverted") (tests).
  - [ ] AC6.5 "Change network" on `wlan1` sends the connect for `wlan1` only (test).
  - [ ] AC6.6 A 401 triggers one token re-read over BLE and a retry; a second 401 shows an error (test).
  - [ ] AC6.7 After a switch, a Changed notification or the poll timeout triggers a BLE Info re-read and the dashboard updates to the new IP (test).
  - [ ] AC6.8 Leaving the dashboard disconnects BLE; the Pi list waits for `discovery.idle()`, reloads and rescans (test).
  - [ ] AC6.9 `flutter analyze` is clean and `flutter test` passes (all existing tests updated, none deleted except `ManagePiPage` ones).

## Out of scope
- Ethernet configuration (DHCP or static), hidden SSIDs, WPA-Enterprise/WEP, forgetting saved networks.
- Renaming or deleting Pis, changing the PIN from the app, rotating the API token.
- TLS for the HTTP API (the token travels in clear on the LAN; documented).
- Adding the iOS Wi-Fi-info entitlement to the Xcode project.
- Older Raspberry Pi OS images using wpa_supplicant/dhcpcd.

## Risks / notes
- **Not verifiable without hardware:** NetworkManager D-Bus behavior, BLE long writes and pairing, and switching networks on a real Pi. Unit tests use fakes; a manual checklist is added to the README.
- Switching the interface the phone is using drops the HTTP request. That's why connect is fire-and-forget (202) and the app falls back to BLE.
- On Android 12+, reading the SSID needs fine location; the BLE permissions keep `neverForLocation`.
- A new `pi-install.sh` isn't needed: the unit file ships with each release.
