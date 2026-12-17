# OpenVPN configs (with HTTP proxy)
**Request:** Open vpn: Ability to upload an openvpn config on PI page, to set it up, also we should be able to see all available configs, switch between them, or disconnect. Also the openvpn shouldn't be the default gateway, we need it for future features, like hotspot, forwarded packets, ... so multiple configs can be connected as well. Ability to add http proxy is an important feature too on this scope
**Status:** APPROVED

## Goal
On a Pi's dashboard, the user can upload `.ovpn` files, see every stored config and its live state, and connect, disconnect, edit or delete each one. Several tunnels can be up at once. A tunnel is never the default gateway and never changes DNS. Each config can optionally reach its VPN server through an HTTP proxy, with optional Basic auth.

## Decisions / answered questions
- Q: What does "HTTP proxy" mean? → A: OpenVPN's standard `http-proxy` option. It is set per config (host, port, optional Basic auth with username and password), and OpenVPN connects to the VPN server through that proxy.
- Q: How does the Pi run OpenVPN? → A: The real `openvpn` binary runs in one **transient systemd unit** per config, started and stopped over systemd D-Bus. The server itself still spawns no processes. Needs the `openvpn` apt package on the Pi.
- Q: Routing? → A: **Only pushed IPv4 subnet routes** are applied (pull-filter allow-list after round 2/R4; pushed IPv6 routes are dropped; a VPN server is trusted not to push very wide /1–/7 IPv4 routes, documented). Default-route pushes are dropped (`redirect-gateway`, `def1` halves, `::/0`-style routes), and so are DNS pushes.
- Q: "Switch"? → A: There is no switch action. Each config is connected or disconnected on its own, and any number can be up at the same time.
- Q: After a reboot? → A: The desired state ("connected") is saved on disk and re-applied at startup and by the existing 30 s reconciler.
- Lead decisions (change in review if needed):
  - VPN management is available over **HTTP only**, not BLE, because uploading a file over BLE is impractical. In BLE-only mode the dashboard shows a hint.
  - Configs that use `auth-user-pass` (with no inline block) need a username and password at upload time. These are stored on the Pi (mode 0600) and **never returned** by the API.
  - Encrypted private keys (`askpass`) and `tap` devices are out of scope and rejected with a clear message.
  - Maximum **16** configs.

## Approach

### Config sanitizing (core, the security boundary)
Uploaded text is UTF-8, at most 256 KiB, with no NUL characters. It is parsed line by line. A leading `--` is ignored, and `#` and `;` start comments. Inline blocks are `<tag>…</tag>`.
- **Allowed** (copied verbatim): common client directives, e.g. `client`, `tls-client`, `pull`, `proto`, `remote`, `remote-random`, `resolv-retry`, `nobind`, `persist-key`, `persist-tun`, `remote-cert-tls`, `verify-x509-name`, `cipher`, `data-ciphers`, `data-ciphers-fallback`, `auth`, `key-direction`, `comp-lzo`, `compress`, `allow-compression`, `tun-mtu`, `mssfix`, `fragment`, `keepalive`, `ping*`, `connect-retry*`, `reneg-sec`, `tls-version-min`, `tls-cipher`, `verb`, `mute`, `user`, `group`, `route` and `route-ipv6` (validated: `route` to `0.0.0.0` or `128.0.0.0`, and IPv6 prefixes shorter than /8 are dropped), and others. The implementer writes the full list as a `const` with doc comments.
- **Allowed inline blocks:** `ca`, `cert`, `key`, `tls-auth`, `tls-crypt`, `tls-crypt-v2`, `extra-certs`, `auth-user-pass`. `ca`, `cert`, `key`, `tls-auth` and `tls-crypt` given as a **file path** are rejected: the file doesn't exist on the Pi, so it must be inline.
- **Dropped and reported** in `ignored`: script and DNS hooks (`script-security`, `up`, `down`, `route-up`, `route-pre-down`, `ipchange`, `plugin`, `dhcp-option`, `block-outside-dns`, `setenv`, `register-dns`), `redirect-gateway`, `redirect-private`, default routes, and directives the server owns (`dev`, `dev-type`, `auth-user-pass <file>`, `http-proxy*`, `auth-retry`, `pull-filter`).
- **Rejected** (400, message gives the line number and directive name, but no other content): anything else, e.g. `config`, `cd`, `chroot`, `log*`, `status`, `writepid`, `management*`, `tls-verify`, `auth-user-pass-verify`, `iproute`, `askpass`, `dev tap`, `<connection>`, and unknown directives. Also rejected: a config with no `remote`.
- **Generated file** `openvpn.conf` = the sanitized lines, then a server-owned tail:
  ```
  dev rvpn<id>
  dev-type tun
  script-security 1
  auth-retry none
  pull-filter ignore "redirect-gateway"
  pull-filter ignore "redirect-private"
  pull-filter ignore "route 0.0.0.0"
  pull-filter ignore "route 128.0.0.0"
  pull-filter ignore "route-ipv6 ::/"
  pull-filter ignore "route-ipv6 2000::/"
  pull-filter ignore "route-ipv6 8000::/"
  pull-filter ignore "dhcp-option"
  pull-filter ignore "block-outside-dns"
  auth-user-pass <dir>/auth.txt                    # only with credentials
  http-proxy <host> <port> [<dir>/proxy-auth.txt basic]   # only with proxy
  ```
- **Proxy validation:**
  - Host: a DNS name (`[A-Za-z0-9.-]`, at most 253 characters) or an IP literal.
  - Port: 1–65535.
  - Username and password: 1–256 characters, no control characters or newlines.
  - A proxy requires TCP: every `proto` and `remote … <proto>` must be TCP, else 400 "HTTP proxy needs a TCP config".
  - The same character rules apply to VPN credentials.

### Storage (core)
`VPN_DIR` (default `/var/lib/rpi-netmgr/vpn`, mode 0700) contains:
- `index.json`: `{"configs":[{"id":3,"name":"Home","autoconnect":true,"username":"bob"|null,"proxy":{"host","port","username"|null}|null}]}`
- per config, `<id>/`:
  - `source.ovpn` (sanitized)
  - `openvpn.conf` (generated)
  - `auth.txt` and `proxy-auth.txt` (0600, `user\npass\n`)

All writes are atomic (temp file 0600, then rename). The helper `write_atomically`/`create_private_dir` moves from `free.rs` into a shared `fsutil.rs` module.
- **IDs:** 1–16, the lowest free one.
- **Names:** 1–64 characters, no control characters, unique (case-insensitive). Default: the uploaded file name without its extension (the app sends it).
- **Device:** `rvpn<id>`. **Unit:** `rpi-netmgr-vpn<id>.service`.
- A corrupt index is logged and treated as empty, like `FreeStore`.

### Core service: `vpn` module
- **`VpnBackend` port** (object-safe, `BoxFuture`):
  - `start(unit, conf_path)`
  - `stop(unit)`
  - `unit_state(unit) -> UnitState {Inactive, Activating, Active, Failed, Deactivating}`
  - `openvpn_installed() -> bool`

  The tunnel IPv4 is read with `if-addrs` in core (on a blocking task in the server, or synchronously in core; it is cheap).
- **`VpnService`:** `list`, `create`, `update`, `connect`, `disconnect`, `delete`, `reconcile`, with a per-id busy guard (409 `Busy`) like `WifiService::hold`.
- **State** comes from the unit state plus the device IPv4:
  - `connected`: the unit is active and the device has an IPv4
  - `connecting`: the unit is activating, or active with no IP yet
  - `failed`: the unit failed
  - `disconnected`: otherwise
- **connect:** sets `autoconnect=true` (persisted), then starts the unit. **disconnect:** sets `autoconnect=false`, then stops the unit. **update** on a running tunnel rewrites the files and restarts the unit. **delete** stops the unit, then removes the directory and the index entry.
- **reconcile** (startup and every 30 s):
  - If `autoconnect` is set and the unit is inactive or not loaded, start it. Failed units are left alone, so auth errors don't cause restart loops; the user reconnects by hand.
  - If `autoconnect` is not set and the unit is active, stop it.
- New `Error` variants are not needed: use `InvalidInput`, `NotFound`, `Busy`, `Conflict` (too many configs, duplicate name) and `Unavailable` (systemd or openvpn missing).

### Server
- **`net/systemd.rs`** (Linux, zbus): `org.freedesktop.systemd1.Manager`.
  - `start`: `ResetFailedUnit` (errors ignored), then `StartTransientUnit(unit, "replace", [Description, Type=simple, ExecStart=[("/usr/sbin/openvpn", ["/usr/sbin/openvpn","--suppress-timestamps","--config",<conf_path>], false)]], [])`.
  - `stop`: `StopUnit(unit,"replace")`; "no such unit" counts as success.
  - `unit_state`: `GetUnit` → `Unit.ActiveState`; `NoSuchUnit` means `Inactive`.
  - `openvpn_installed`: `/usr/sbin/openvpn` exists.

  The unit name and config path are always server-generated, never user input. On non-Linux, `UnavailableVpnBackend` is used.
- **Routes** (Bearer):

| Method / path | Body | Response |
|---|---|---|
| `GET /api/v1/vpn` | – | 200 `{"openvpn_installed":bool,"configs":[VpnConfig]}` |
| `POST /api/v1/vpn` | `{"name","config","username"?,"password"?,"proxy"?:{"host","port","username"?,"password"?}}` (body limit 512 KiB) | 201 `{"config":VpnConfig,"ignored":[string]}`; 400 invalid, 409 too many or duplicate name |
| `PATCH /api/v1/vpn/{id}` | `{"name"?, "credentials"?: {"username","password"} \| null, "proxy"?: {…} \| null}`. Omitted means unchanged, `null` removes. A proxy object replaces the old one completely, so a password is needed whenever a username is given | 200 `{"config":VpnConfig}` |
| `POST /api/v1/vpn/{id}/connect` | – | 202 `{"config":VpnConfig}` |
| `POST /api/v1/vpn/{id}/disconnect` | – | 200 `{"config":VpnConfig}` |
| `DELETE /api/v1/vpn/{id}` | – | 204 |

  `VpnConfig` = `{"id":3,"name","device":"rvpn3","state":"disconnected|connecting|connected|failed","ipv4":string|null,"autoconnect":bool,"username":string|null,"proxy":{"host","port","username":string|null}|null}`. Passwords never appear, and neither does `Debug` output of request bodies (custom redacting `Debug`). The JSON rejection message is generic, as in `bad_body`.
- **Wiring:**
  - `config.rs`: `VPN_DIR`.
  - `state.rs`: `vpn: Arc<VpnService>`.
  - `main.rs`: load the store, reconcile at startup (bounded), and add VPN reconcile to the existing reconciler loop.
- **Docs:** `backend/README.md` gets the API section, the prerequisite `sudo apt install openvpn`, a routing note and a manual checklist. The systemd unit file needs no change: transient units run outside our sandbox, and D-Bus is already reachable. Its comment is updated to mention systemd D-Bus.

### App
- **Dependency:** `file_picker` (`flutter pub add file_picker`). Use `FileType.any`, then check for an `.ovpn` or `.conf` extension in Dart (avoids iOS UTI issues). Read the bytes and decode them as UTF-8; reject files over 256 KiB on the client.
- **`models/vpn.dart`:** `VpnConfig`, `VpnProxy`, `VpnList` (`openvpn_installed`), `VpnState` enum (unknown values map to `disconnected`), and `fromJson` with `FormatException` on bad data, like `network.dart`.
- **`PiApiClient`:** `listVpn`, `createVpn` (returns the config and the `ignored` list; 30 s timeout), `updateVpn`, `connectVpn`, `disconnectVpn`, `deleteVpn` (204, no body).
- **Dashboard:** a new "VPN" section below the interfaces (`features/vpn/vpn_section.dart`):
  - Each config is a row with its name, a state badge (`StatusBadge` tones), the tunnel IP and a connect/disconnect toggle. Tapping a row opens the edit page.
  - An "Add VPN" button.
  - A notice when `openvpn_installed` is false ("Install openvpn on the Pi: sudo apt install openvpn").
  - A notice in BLE-only mode, when there is no HTTP client.
  - Polls `listVpn` every 2 s while any config is `connecting` (stops after 60 s or when the page is disposed), and refreshes after each action.
- **`features/vpn/vpn_controller.dart`:** a `ChangeNotifier` that owns the list, busy flags per id, polling, and error text for each `PiApiErrorKind`.
- **`features/vpn/vpn_edit_page.dart`** (add and edit):
  - Fields: file picker (add only), name (pre-filled from the file name), credentials (username/password; shown when the file contains a bare `auth-user-pass` line, or for an existing config with a username), and an HTTP proxy switch with host, port, and a "Basic auth" switch with username and password.
  - After an upload, shows the `ignored` directives as an info notice.
  - Edit mode adds Delete (with a confirm dialog). Passwords are never pre-filled: the edit form asks for them again if credentials or the proxy auth are changed.
- Uses the Keel design system widgets (`design_system.dart`). No secrets are logged.

## Work packages

### WP1 — Core: VPN domain, sanitizer, store, service
- Owns files: `backend/crates/core/src/vpn.rs` (new; split into `vpn/mod.rs`, `vpn/sanitize.rs`, `vpn/store.rs` if large), `backend/crates/core/src/fsutil.rs` (new), `backend/crates/core/src/free.rs` (use `fsutil`), `backend/crates/core/src/lib.rs`, `backend/crates/core/Cargo.toml`
- Depends on: none
- Tasks: everything under "Config sanitizing", "Storage" and "Core service" above. Public API: `VpnBackend`, `UnitState`, `VpnService::{new(backend, store), list, create, update, connect, disconnect, delete, reconcile}`, `VpnStore::load(dir) -> (Self, Option<LoadWarning>)`, request/response types (`CreateVpn`, `UpdateVpn`, `ProxySettings`, `Credentials`, `VpnConfig`, `VpnList`, `Created { config, ignored }`) with serde as in the contract, and redacting `Debug` for anything holding a password.
- Acceptance criteria:
  - [ ] AC1.1 The sanitizer implements the allow / drop-and-report / reject rules. Rejection messages contain only the line number and directive name. File-path `ca`/`cert`/`key`/`tls-auth`/`tls-crypt` are rejected. A config without `remote` is rejected.
  - [ ] AC1.2 The generated `openvpn.conf` always ends with the server-owned tail above. User `dev`, `pull-filter`, `redirect-gateway`, script directives and default routes never reach it.
  - [ ] AC1.3 A config with a bare `auth-user-pass` and no inline block or credentials is rejected (400). Credentials and proxy auth are written to 0600 files and never serialized or printed by `Debug`.
  - [ ] AC1.4 Proxy validation (host, port, auth fields, TCP-only) holds on both create and update.
  - [ ] AC1.5 The store is atomic and 0600/0700, and IDs are 1–16, the lowest free one. Duplicate names and a 17th config give `Conflict`. A corrupt index gives an empty store plus a warning.
  - [ ] AC1.6 The state mapping (unit state + device IPv4) and connect, disconnect, update (restart if running), delete and reconcile behave as specified, with per-id `Busy` exclusion and no lock held across `.await`.
  - [ ] AC1.7 `free.rs` keeps its behavior after moving to `fsutil`. `cargo fmt --check && cargo clippy --all-targets -- -D warnings` is clean.

### WP2 — Server: systemd adapter, routes, wiring, docs
- Owns files: `backend/crates/server/src/net/systemd.rs` (new), `backend/crates/server/src/net/mod.rs`, `backend/crates/server/src/routes.rs`, `backend/crates/server/src/state.rs`, `backend/crates/server/src/config.rs`, `backend/crates/server/src/main.rs`, `backend/crates/server/src/error.rs` (only if needed), `backend/crates/server/Cargo.toml`, `backend/README.md`, `backend/deploy/rpi-netmgr.service` (comment only)
- Depends on: WP1
- Tasks: everything under "Server" above.
- Acceptance criteria:
  - [ ] AC2.1 The systemd adapter starts, stops and queries transient units over D-Bus with server-generated unit names and paths only. A failed unit is reset before a restart. A missing unit counts as inactive or stopped. Non-Linux builds use the unavailable stub.
  - [ ] AC2.2 All 6 routes exist behind the bearer auth with the exact JSON shapes and status codes in the table. `POST /vpn` has a 512 KiB body limit. Bad JSON gives a generic message.
  - [ ] AC2.3 `VPN_DIR` config (non-empty) is read. Startup loads the store, logs warnings and runs a bounded VPN reconcile. The 30 s loop also reconciles VPNs. Shutdown is unchanged.
  - [ ] AC2.4 No password reaches logs or responses.
  - [ ] AC2.5 The README documents the API, the openvpn prerequisite, routing and a checklist.
  - [ ] AC2.6 `cargo fmt --check && cargo clippy --all-targets -- -D warnings` is clean on macOS. `deploy/build-arm64.sh` succeeds, if Docker is available (report it if not).

### WP3 — App: models, API client, VPN UI
- Owns files: `frontend/pubspec.yaml`, `frontend/pubspec.lock`, `frontend/lib/models/vpn.dart` (new), `frontend/lib/api/pi_api_client.dart`, `frontend/lib/features/vpn/vpn_controller.dart` (new), `frontend/lib/features/vpn/vpn_section.dart` (new), `frontend/lib/features/vpn/vpn_edit_page.dart` (new), `frontend/lib/features/dashboard/dashboard_page.dart`, `frontend/lib/features/dashboard/dashboard_controller.dart` (only to expose the HTTP client or online state), plus platform files only if `file_picker` requires them
- Depends on: none (codes against the API contract above; runs in parallel with WP1)
- Tasks: everything under "App" above.
- Acceptance criteria:
  - [ ] AC3.1 Models parse the contract defensively, and the client implements the 6 calls with correct methods, paths, bodies, timeouts and error mapping.
  - [ ] AC3.2 The dashboard shows the VPN section with each config's state and IP, the connect/disconnect toggle, the not-installed notice and the BLE-only notice. Several configs can be connected at once.
  - [ ] AC3.3 Add flow: pick an `.ovpn`/`.conf` file (≤256 KiB, UTF-8), set the name, credentials when needed and an optional proxy with Basic auth, upload, and show the ignored directives.
  - [ ] AC3.4 Edit flow: rename, change or remove credentials, change or remove the proxy, delete with a confirm dialog. Passwords are never pre-filled or logged.
  - [ ] AC3.5 Polling only runs while something is connecting, stops on dispose, and has no `setState` after dispose.
  - [ ] AC3.6 `flutter analyze` is clean.

## Out of scope
- Using the tunnels: hotspot, forwarding, NAT and policy routing (later features use the `rvpn<id>` devices).
- VPN management over BLE, `tap` mode, encrypted private keys, `<connection>` blocks, viewing or downloading the uploaded config.
- A system-wide HTTP proxy, or a proxy server on the Pi.
- Installing `openvpn` automatically (it is documented, and the app shows a notice).

## Risks / notes
- A server could push unusual wide routes, e.g. `64.0.0.0/2`. Only the standard default and `def1` patterns are filtered. This is documented in the README.
- Pushed routes from two VPNs can overlap; the most recently connected one wins in the main table. This is acceptable per the routing decision.
- `Type=simple`: "connected" depends on the device having an IPv4, so a tunnel that is only IPv6 shows as `connecting`. This is documented.
- Linux-only code (zbus systemd adapter) is only fully compiled by `deploy/build-arm64.sh`.
