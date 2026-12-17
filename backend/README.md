# rpi-netmgr backend

> **Just want to install it on a Pi?** Use the one-line installer from the [root README](../README.md#install). This file is for development: building, deploying a dev build and the backend's internals.

Rust backend for the Raspberry Pi Network Manager. A single binary, `rpi-netmgr-server`, runs:

- **HTTP API** (axum) under `/api/v1`, listening on `BIND_ADDR`. Every route except `/health` needs a Bearer token (see [HTTP API](#http-api)).
- **BLE IP discovery and Wi-Fi provisioning** (Linux only, via BlueZ/`bluer`): a GATT service that lets the mobile app find the Pi's private IPv4 address, HTTP port and API token, and manage its Wi-Fi interfaces when the Pi has no network. Before the app can use it, it must unlock the service with a fixed PIN.
- **Wi-Fi management** through NetworkManager over the system D-Bus: status, scan and connect, per Wi-Fi interface (`wlan0`, a USB dongle `wlan1`, …), with automatic revert to the previous network when a switch fails. A Wi-Fi interface can also be **freed** (kept disconnected for later use, e.g. a hotspot) while the Pi stays connected over another interface (see [Freeing a Wi-Fi interface](#freeing-a-wi-fi-interface)).
- **Wi-Fi hotspot** (HTTP only) on a free Wi-Fi interface: SSID, WPA2 password, band and hidden flag; on/off; client list with block/unblock. Clients get their own subnet and by default reach only the Pi (no internet, no LAN), enforced with nftables (see [Hotspot](#hotspot)).
- **OpenVPN configs** (HTTP only): upload `.ovpn` files, then connect and disconnect each one independently, optionally through an HTTP proxy. Several tunnels can be up at once; none becomes the default gateway or changes DNS. Each tunnel runs as a transient systemd unit started over D-Bus (see [OpenVPN](#openvpn)).
- **Policy routes** (HTTP only): an ordered list of "these sources → these destinations via a VPN / an uplink interface / blocked" rules, with live aliases (This Pi, hotspots, local networks, Internet), a per-route kill switch and DNS redirect, applied with nftables marks and `ip rule`s (see [Policy routes](#policy-routes)).

The BLE part runs as a background task next to the HTTP server. If Bluetooth is unavailable (no adapter, `bluetoothd` down), the error is logged and BLE retries every 30 s. The HTTP API keeps running.

Workspace layout:
- `crates/core` (`rpi-netmgr-core`): domain logic (IP selection, PIN guard, Wi-Fi service and validation, API token, OpenVPN config sanitizing, storage and service). No HTTP, D-Bus or BlueZ dependencies.
- `crates/server` (`rpi-netmgr-server`): HTTP server, auth, config, the NetworkManager and systemd adapters (`net`) and the `ble` module (BlueZ parts Linux-only; the Wi-Fi command protocol in `ble/wifi_cmd.rs` is plain code that compiles everywhere).
- `deploy/rpi-netmgr.service`: systemd unit.
- `deploy/build-arm64.sh`, `deploy/deploy.sh`, `deploy/pi-install.sh`, `deploy/pi-bootstrap.sh`: build on the dev machine and deploy to a Pi (see [Deploy to a Pi](#deploy-to-a-pi)).

## Prerequisites (Raspberry Pi)

- Raspberry Pi OS / Debian (or another Linux) with a Bluetooth LE adapter.
- **NetworkManager** managing the network interfaces. This is the default on **Raspberry Pi OS Bookworm (12) and later**. Older images that use `dhcpcd`/`wpa_supplicant` aren't supported: Wi-Fi calls then fail with `503`/`unavailable` (status, BLE IP discovery and the rest of the API keep working).
  ```sh
  systemctl is-active NetworkManager   # must be active
  nmcli device status                  # wlan0 (and any dongle) must not be "unmanaged"
  ```
  The server talks to NetworkManager over the system D-Bus only; it never runs `nmcli` or any other process, so passwords never appear in a command line. Root is allowed to use NetworkManager by its default polkit policy.
- **BlueZ ≥ 5.50** with `bluetoothd` running:
  ```sh
  bluetoothctl --version          # must be >= 5.50
  systemctl status bluetooth      # must be active (running)
  sudo rfkill unblock bluetooth   # if the adapter is soft-blocked
  ```
- **OpenVPN** (only for the VPN feature):
  ```sh
  sudo apt install openvpn
  ls -l /usr/sbin/openvpn      # must exist
  ```
  Only the binary is used; the package's own `openvpn@`/`openvpn-client@` units stay unused. Without it, `GET /vpn` reports `"openvpn_installed":false` and connecting fails with `503`; uploading, listing, editing and deleting configs still work. Tunnels are started by **systemd** (`org.freedesktop.systemd1` over the system D-Bus; root is allowed by default), so systemd must be the init system.
- **nftables** (only for the hotspot feature):
  ```sh
  sudo apt install nftables
  ls -l /usr/sbin/nft          # must exist
  ```
  Only the binary is used (the `nftables.service` ruleset is left alone). Without it, `GET /hotspot` reports `"firewall_available":false` and turning a hotspot on fails with `503`: NetworkManager's shared mode would otherwise NAT hotspot clients to the internet. The ruleset is loaded by **systemd** as a transient oneshot unit, like the VPN tunnels.
  A **5 GHz** hotspot also needs a regulatory country (e.g. `sudo raspi-config` → Localisation → WLAN Country, or `iw reg get` not showing `country 00`) and driver support for AP mode on 5 GHz; otherwise the hotspot shows `failed` with NetworkManager's error.
- **iproute2, nftables and procps** (only for policy routes):
  ```sh
  sudo apt install iproute2 nftables procps
  ls -l /usr/sbin/ip /usr/sbin/nft /usr/sbin/sysctl   # must all exist
  ```
  Only the binaries are used, run by **systemd** as transient oneshot units (see [Policy routes](#policy-routes)). Without any of them, `GET /routes` reports `"available":false` and enabled routes show `error`; routes can still be stored, edited, reordered and deleted.
- Build dependencies (only for a native Linux build; `deploy/build-arm64.sh` brings its own in Docker):
  ```sh
  sudo apt install build-essential pkg-config libdbus-1-dev
  ```
  plus a Rust toolchain (stable, edition 2024) from <https://rustup.rs>.
- **Permissions:** the server talks to `bluetoothd` over the system D-Bus to register the GATT application, the advertisement and a pairing agent. Either:
  - run it as **root** (this is what the provided systemd unit does), or
  - run it as a dedicated user in the `bluetooth` group. Debian/Raspberry Pi OS's `/etc/dbus-1/system.d/bluetooth.conf` allows that group to use `org.bluez`. Check your distro's policy file; if it doesn't allow the group, add a `<policy group="bluetooth">` block that allows `send_destination="org.bluez"`.

### Troubleshooting: phone can't re-pair after deleting its bond

If the phone "forgets" the Pi (e.g. "Forget device") but the Pi still keeps the old bond, the new pairing fails: the phone's pairing ends at once (BOND_BONDING → BOND_NONE) and the app shows **"Bluetooth error"**. BlueZ's default `JustWorksRepairing = never` (in `/etc/bluetooth/main.conf`) rejects a Just Works re-pair for an already-bonded device before the server's pairing agent is even asked. Fix it with one of these:

- **One-off:** on the Pi, remove the stale bond, then pair again from the phone:
  ```sh
  bluetoothctl devices Paired         # find the phone's address
  bluetoothctl remove <phone-addr>
  ```
- **Permanent:** in `/etc/bluetooth/main.conf`, under `[General]`, set
  ```ini
  JustWorksRepairing = confirm
  ```
  then run `sudo systemctl restart bluetooth`. With `confirm`, BlueZ asks the server's agent (RequestAuthorization), which accepts, so re-pairing works; `always` has the same effect without asking the agent. Trade-off: any nearby device can then replace an existing bond without user confirmation. This is acceptable here because the app PIN, not pairing, gates access.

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

On macOS and other non-Linux systems, BLE code is not compiled and `BLE_ENABLED` defaults to `false`, so `cargo build` / `cargo clippy` work without BlueZ. The project has no automated tests; Linux-only code is checked by the arm64 build (`deploy/build-arm64.sh`) and the manual checklist below.

Checks:
```sh
cargo fmt --check && cargo clippy --all-targets -- -D warnings
cargo build
```

## Configuration (environment variables)

| Variable | Default | Description |
|---|---|---|
| `BIND_ADDR` | `0.0.0.0:8080` | HTTP listen address. Its port is the `port` reported over BLE. If the IP is a specific IPv4 (not `0.0.0.0`), that IP is reported as-is. |
| `RUST_LOG` | `rpi_netmgr_server=debug,tower_http=info` | `tracing` env-filter directive, e.g. `info` or `rpi_netmgr_server=trace`. |
| `API_TOKEN_FILE` | `/var/lib/rpi-netmgr/api-token` | HTTP API token file. Created on first start (64 hex chars from the OS RNG, mode `0600`, written atomically); reused afterwards; regenerated if its content is invalid. The systemd unit creates the directory with `StateDirectory=rpi-netmgr` (`StateDirectoryMode=0700`). |
| `FREE_IFACES_FILE` | `/var/lib/rpi-netmgr/free-ifaces.json` | Persisted set of freed Wi-Fi interfaces, JSON `{"ifaces":["wlan0",…]}`. Written atomically (temp file `0600`, then rename; missing parent dirs created `0700`) on every free/unfree. Missing → nothing is free. Unreadable or corrupt → a warning is logged and nothing is free (the next free/unfree rewrites it). An empty value is a startup error. Lives in the same `StateDirectory` as the token, so it survives reboots, updates and rollbacks. |
| `VPN_DIR` | `/var/lib/rpi-netmgr/vpn` | Stored OpenVPN configs (see [OpenVPN](#openvpn)): `index.json` plus one `<id>/` directory per config. Created `0700` on first upload; every file is written atomically with mode `0600`. Missing → no configs. Unreadable or corrupt index → a warning is logged and the store is empty. An empty value is a startup error. Inside the same `StateDirectory`, so it survives reboots, updates and rollbacks. |
| `HOTSPOT_DIR` | `/var/lib/rpi-netmgr/hotspot` | Hotspot state (see [Hotspot](#hotspot)): `config.json` (per-interface SSID, password, band, hidden, enabled, subnet index, blocked MACs) and `firewall.nft` (the last rendered ruleset). Created `0700`; every file is written atomically with mode `0600` (it holds the hotspot passwords). Missing → no hotspots. Unreadable or corrupt → a warning is logged and the store is empty. An empty value is a startup error. Inside the same `StateDirectory`, so it survives reboots, updates and rollbacks. |
| `ROUTES_DIR` | `/var/lib/rpi-netmgr/routes` | Policy routes (see [Policy routes](#policy-routes)): `routes.json` (the ordered list) and the rendered `routes.ip` and `routes.nft`. Created `0700`; every file is written atomically with mode `0600`. Missing → no routes. Unreadable or corrupt → a warning is logged and the store is empty. An empty value is a startup error. Inside the same `StateDirectory`. |
| `BLE_ENABLED` | `true` on Linux, `false` elsewhere | Enables BLE IP discovery. Accepts only `true`/`false`/`1`/`0` (any case). Any other value, including an empty string, is a startup error. If set to `true` on a non-Linux system, a warning is logged and BLE is skipped; `BLE_PIN` is then not required. |
| `BLE_PIN` | *(none; required when BLE is enabled)* | App-level PIN, **6–16 ASCII digits**. Missing or invalid → the server refuses to start. It is never logged, and it is redacted in `Debug` output. |
| `BLE_DEVICE_NAME` | the Pi's hostname, else `rpi-netmgr` | BLE local name in the advertisement. When unset, the hostname is read from `/proc/sys/kernel/hostname` (file read, no command) and sanitized: trimmed, only ASCII letters, digits, `-`, `_` and `.` kept, cut to **20 bytes**. If the hostname can't be read or nothing is left, `rpi-netmgr` is used. An explicit value is used as given; it must not be empty or whitespace-only (startup error). Keep it at 20 bytes or less so it fits in the scan response. |
| `BLE_IFACE` | *(unset)* | Preferred network interface (e.g. `wlan0`). When set, **only** this interface is considered for the reported IP. An empty value counts as unset. |

`BLE_PIN`, `BLE_DEVICE_NAME` and `BLE_IFACE` are only read and checked when BLE is actually enabled on Linux.

## IP selection rules

The reported IP is computed when `BIND_ADDR` is unspecified (`0.0.0.0`). Interfaces are enumerated through the OS API (`if-addrs`, no shell commands):

1. Only **private RFC1918 IPv4** addresses: `10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`. Public, loopback and link-local addresses are ignored.
2. **Virtual interfaces are skipped:** `lo`, `docker*`, `br-*`, `veth*`, `virbr*`.
   **Hotspot interfaces are always skipped** (also when set as `BLE_IFACE`): while a hotspot is enabled on an interface, its address is the hotspot gateway `10.42.<k>.1`, which a phone on the uplink can't reach. With `BLE_IFACE` set to such an interface, the result is "no IP".
3. If `BLE_IFACE` is set, only that interface is used. If it has no private IPv4, the result is "no IP".
4. Otherwise, rank by type: **wired** (`eth*`, `en*`) before **wireless** (`wlan*`, `wl*`) before everything else.
5. Ties are broken by interface name, then by IP, so the result is deterministic.
6. If nothing matches, the payload has `"ip": null`. This is not an error: the app should show "Pi not on network yet".

If `BIND_ADDR` has a specific IPv4 (e.g. `192.168.1.20:8080`), that IP is reported directly.

The value is re-computed every 5 s. When it changes, connected subscribers get a notification.

## HTTP API

Base URL: `http://<ip>:<port>/api/v1` (the IP and port the app reads over BLE Info).

**Authentication.** Every route except `GET /health` requires
```
Authorization: Bearer <token>
```
The token is the content of `API_TOKEN_FILE` (default `/var/lib/rpi-netmgr/api-token`). The app gets it over the PIN-gated BLE **Token** characteristic. A missing or wrong token → `401 {"error":"unauthorized"}`. The check is constant-time. To rotate the token, stop the service, delete the file and start it again (apps then re-read it over BLE after their next `401`).

| Method / path | Success | Errors |
|---|---|---|
| `GET /health` | `200 {"name":"rpi-netmgr","version":"…"}`, no auth | — |
| `GET /network` | `200 {"hostname","version","primary_ip","port","interfaces":[Interface]}` | 401, 503 |
| `GET /wifi/{iface}/networks` | `200 {"networks":[Network]}` (rescans first; takes a few seconds) | 400 bad name, 401, 404 unknown or not Wi-Fi, 503 |
| `POST /wifi/{iface}/connect` body `{"ssid":"…","password":"…"\|null}` | `202 {"operation":Operation}` (state `connecting`). If the interface is free, it is unfreed first. | 400 invalid SSID/password, 401, 404, 409 a connect (or a free/unfree) already runs on this interface, 503 |
| `POST /wifi/{iface}/free` (no body) | `200 {"interface":Interface}` with `"free":true`. Idempotent. | 400 bad name, 401, 404 unknown or not Wi-Fi, 409 busy (`{"error":"busy: …"}`: a connect or free/unfree runs on it) or conflict (`{"error":"conflict: no other connected interface"}`), 500 the free set couldn't be saved, 503 |
| `POST /wifi/{iface}/unfree` (no body) | `200 {"interface":Interface}` with `"free":false`. Idempotent (also for an interface that isn't free). | 400, 401, 404, 409 busy (a free/unfree runs on it), 500, 503 |
| `GET /vpn` | `200 {"openvpn_installed":bool,"configs":[VpnConfig]}` (sorted by id) | 401 |
| `POST /vpn` body `{"name","config","username"?,"password"?,"proxy"?:Proxy}` (max 512 KiB) | `201 {"config":VpnConfig,"ignored":[string]}` (stored disconnected) | 400 invalid name/config/credentials/proxy, 401, 409 duplicate name or 16 configs stored, 413 body too large, 500 |
| `PATCH /vpn/{id}` body `{"name"?,"credentials"?:{"username","password"}\|null,"proxy"?:Proxy\|null}` | `200 {"config":VpnConfig}`. A running tunnel is restarted when credentials or proxy change. | 400, 401, 404, 409 busy or duplicate name, 500, 503 |
| `POST /vpn/{id}/connect` (no body) | `202 {"config":VpnConfig}` (usually `connecting`; poll `GET /vpn`) | 401, 404, 409 busy, 500, 503 openvpn or systemd missing |
| `POST /vpn/{id}/disconnect` (no body) | `200 {"config":VpnConfig}` | 401, 404, 409 busy, 500, 503 |
| `DELETE /vpn/{id}` | `204` (tunnel stopped, files removed) | 401, 404, 409 busy, 500, 503 |
| `GET /hotspot` | `200 {"firewall_available":bool,"hotspots":[Hotspot]}` (configured interfaces only, sorted) | 401, 503 |
| `PUT /hotspot/{iface}` body `{"ssid","password","band"?:"2.4"\|"5","hidden"?:bool}` (max 4 KiB) | `200 {"hotspot":Hotspot}`. Creates or replaces the config (a new one is off). If the hotspot is on, the profile is re-applied and re-activated. | 400 invalid field or malformed body, 401, 404 unknown or not Wi-Fi, 409 busy or no subnet left, 500, 503 |
| `POST /hotspot/{iface}/enable` (no body) | `202 {"hotspot":Hotspot}` (usually `starting`; poll `GET /hotspot`) | 400, 401, 404 not Wi-Fi or not configured, 409 busy or `conflict: interface is not free`, 500, 503 nftables missing or NetworkManager/systemd down |
| `POST /hotspot/{iface}/disable` (no body) | `200 {"hotspot":Hotspot}`. Idempotent. | 400, 401, 404, 409 busy, 500, 503 |
| `DELETE /hotspot/{iface}` | `204`: turns it off, then deletes the profile and the config | 400, 401, 404, 409 busy, 500, 503 |
| `GET /hotspot/{iface}/clients` | `200 {"clients":[Client]}` | 400, 401, 404, 500, 503 |
| `POST /hotspot/{iface}/clients/{mac}/block` and `…/unblock` (no body) | `200 {"clients":[Client]}`. The firewall is re-applied if the hotspot is on. Idempotent. | 400 bad name or MAC, 401, 404, 409 busy or 64 MACs already blocked, 500, 503 |
| `GET /routes` | `200 {"available":bool,"routes":[Route]}` (list order = match order). `available`: `ip`, `nft` and `sysctl` are installed. | 401 |
| `POST /routes` body RouteRequest (max 16 KiB) | `201 {"route":Route}`, appended at the end | 400 invalid field or malformed body, 401, 409 duplicate name or 32 routes, 413, 500 |
| `PUT /routes/{id}` body RouteRequest | `200 {"route":Route}`: full replace, keeps its position | 400, 401, 404, 409 duplicate name, 413, 500 |
| `DELETE /routes/{id}` | `204` | 401, 404, 500 |
| `POST /routes/{id}/enable` and `…/disable` (no body) | `200 {"route":Route}`. Idempotent. | 401, 404, 500 |
| `PUT /routes/order` body `{"ids":[3,1,2]}` | `200 {"routes":[Route]}` in the new order. `ids` must be a permutation of all route ids. | 400 not a permutation or malformed body, 401, 413, 500 |
| `POST /reset` body ResetRequest (max 1 KiB) | `202 {"reset":ResetState}` (state `running`); the reset runs in the background, poll `GET /reset` | 400 no category, `forwarding` without `routes`, or malformed body, 401, 409 `conflict: reset in progress`, 413 |
| `GET /reset` | `200 {"reset":ResetState}` | 401 |

While a reset runs, **every other** `POST`, `PUT`, `PATCH` and `DELETE` route returns `409 {"error":"conflict: reset in progress"}` (the reset gate; after the token check). `GET`s keep working. See [Reset](#reset).

Shapes:
- **Interface:** `{"name":"wlan0","kind":"wifi"|"ethernet","state":"connected"|"connecting"|"disconnected"|"unavailable","ssid":str|null,"signal":0-100|null,"ipv4":"192.168.1.20"|null,"operation":Operation|null,"free":bool}` (`free` is always `false` for Ethernet)
- **Network:** `{"ssid":"Home","signal":0-100,"secure":bool,"in_use":bool}`. Deduplicated by SSID (strongest kept), hidden networks dropped, sorted by signal (strongest first).
- **Operation** (latest connect on that interface): `{"state":"connecting"|"succeeded"|"failed","ssid":"Home","error":null|"wrong_password"|"not_found"|"timeout"|"failed","reverted":bool}`
- **VpnConfig:** `{"id":1-16,"name":"Home","device":"rvpn3","state":"disconnected"|"connecting"|"connected"|"failed","ipv4":"10.8.0.6"|null,"autoconnect":bool,"username":str|null,"proxy":{"host","port","username":str|null}|null}`. Never contains a password or the config text.
- **Proxy** (request): `{"host":"proxy.lan","port":3128,"username"?:str,"password"?:str}`. Username and password are given together (Basic auth) or not at all.
- **Hotspot:** `{"interface":"wlan1","ssid":"PiNet","password":"…","band":"2.4"|"5","hidden":bool,"enabled":bool,"state":"off"|"starting"|"on"|"failed","error":str|null,"gateway":"10.42.1.1","subnet":"10.42.1.0/24","clients_connected":n}`. `state` is `failed` when the hotspot is enabled but neither active nor activating; `error` is the last activation error. The password is returned to the authenticated owner (like a router's admin page) and nowhere else.
- **Client:** `{"mac":"aa:bb:cc:dd:ee:ff","ip":str|null,"hostname":str|null,"connected":bool,"blocked":bool}`. Sorted: connected first, then by MAC.
- **Route:** `{"id":1-32,"name":"Hotspot via Home","enabled":bool,"sources":[Source],"destinations":[Destination],"via":Via,"kill_switch":bool,"dns":"1.1.1.1"|null,"status":"active"|"disabled"|"waiting"|"error","detail":str|null}`. `status`/`detail` come from the last reconcile: `active` = rules loaded and target up; `waiting` = target down or nothing resolvable yet; `error` = VPN/hotspot missing, tools missing or the load failed.
- **RouteRequest:** like Route without `id`, `status` and `detail`; `enabled` defaults to `true`, `kill_switch` to `true`, `dns` to `null`.
- **Source:** `{"type":"this_pi"}` | `{"type":"all_hotspots"}` | `{"type":"hotspot","iface":"wlan1"}` | `{"type":"local_network","iface":"wlan0"}` | `{"type":"cidr","cidr":"192.168.1.0/24"}`
- **Destination:** `{"type":"internet"}` | `{"type":"local_network","iface":"eth0"}` | `{"type":"cidr","cidr":"8.8.8.8/32"}`. `{"type":"hotspot",…}` is rejected with `400` (hotspot clients can't be reached from other networks; see [Policy routes](#policy-routes)).
- **Via:** `{"type":"vpn","id":3}` | `{"type":"interface","iface":"wlan0"}` | `{"type":"block"}`
- **ResetRequest:** `{"routes":bool,"hotspots":bool,"vpns":bool,"free":bool,"wifi":bool,"forwarding":bool}`; a missing field is `false`.
- **ResetState:** `{"state":"idle"|"running"|"done","step":Category|null,"request":ResetRequest|null,"report":ResetReport|null,"started_at":str|null,"finished_at":str|null}`. Timestamps are RFC 3339 UTC (`2026-12-18T09:30:00Z`). `step` is the category running now. `idle` = no reset since the server started; the last `done` state (with its report) stays until the next reset or a restart.
- **ResetReport:** `{"categories":[CategoryResult]}`, always all six in run order. **CategoryResult:** `{"category":Category,"status":"ok"|"partial"|"failed"|"skipped","detail":str|null,"removed":n}`. **Category:** `"routes"|"hotspots"|"vpns"|"free"|"wifi"|"forwarding"`.
- **Errors:** `{"error":"<message>"}` with the status codes above. Busy errors start with `busy: `, conflicts with `conflict: `.

Input rules (the same over BLE): interface name `^[a-zA-Z0-9_-]{1,15}$` and must be a Wi-Fi interface; SSID 1–32 bytes of UTF-8 without control characters; password `null` for open networks, else 8–63 printable ASCII characters or exactly 64 hex characters.

**Connect is fire-and-forget.** The switch runs in the background (up to 30 s), so a phone connected through the interface being switched isn't left hanging. Poll `GET /network` until that interface's `operation.state` is no longer `connecting`. On failure the Pi deletes a profile it just created, re-activates the previous connection on that interface and reports `"reverted":true` (`false` if there was nothing to go back to). Each interface is independent: `wlan0` and `wlan1` can be switched separately.

Passwords are never returned, logged or included in `Debug` output.

### Freeing a Wi-Fi interface

**Free** takes a Wi-Fi interface out of normal use so a later feature (e.g. a hotspot) can use it: the backend disconnects it and turns off its NetworkManager autoconnect, so it stays disconnected. NetworkManager keeps managing it, and saved Wi-Fi profiles are kept. Ethernet interfaces can't be freed (404).

**Safety rule.** Freeing is only allowed while at least one **other** Wi-Fi or Ethernet interface (NetworkManager lists no virtual ones) is `connected` with a private RFC1918 IPv4 (`10/8`, `172.16/12`, `192.168/16`). Interfaces that are free themselves don't count as that remaining link. Otherwise the request is refused with `409 {"error":"conflict: no other connected interface"}` (BLE: `conflict`). The checks run in this order: valid name (400) → Wi-Fi interface (404) → no connect, free or unfree running on it (409 busy) → safety rule (409 conflict). Freeing an already free interface returns 200 again, as long as the rule holds.

**Use again** (`unfree`) removes the interface from the free set and turns autoconnect back on. NetworkManager then reconnects it to the best saved profile by itself (the response may still show `disconnected`; poll `GET /network`). Connecting a free interface to a network (`POST /wifi/{iface}/connect` or the BLE `connect`) also unfrees it first.

**Persistence.** The free set is stored in `FREE_IFACES_FILE` (default `/var/lib/rpi-netmgr/free-ifaces.json`) and survives restarts and reboots. NetworkManager's per-device autoconnect flag is runtime-only (a reboot or a NetworkManager restart resets it), so the server re-applies the set: once at startup before it starts listening (bounded to 15 s), then every **30 s** in the background. Each pass turns autoconnect off and disconnects every stored interface that is present; interfaces that are absent (e.g. an unplugged USB dongle) stay in the set and are handled when they reappear. Failures are logged at `warn` and never stop the server. Worst case, a freed interface reconnects for up to 30 s after NetworkManager restarts.

If the client reaches the Pi through the interface it frees, the response may never arrive. The app then re-reads Info over BLE to get the Pi's new IP.

**Accepted risk: plain HTTP on the LAN.** There is no TLS. The Bearer token, Wi-Fi passwords sent to `/connect`, and uploaded VPN configs, credentials and proxy passwords travel unencrypted over the local network, so anyone who can sniff that network can capture them. This is accepted for a home LAN. Use the BLE path (encrypted link) to send a password when the LAN isn't trusted.

### OpenVPN

VPN management is HTTP-only (uploading a file over BLE is impractical). Each stored config gets an id 1–16 (the lowest free one), a tunnel device `rvpn<id>` and a systemd unit `rpi-netmgr-vpn<id>.service`.

**Upload and sanitizing.** The `config` text must be UTF-8, at most 256 KiB, without NUL characters, and contain a `remote`. Names are 1–64 characters, without control characters or surrounding spaces, unique (case-insensitive). The config is checked line by line against an allow-list (client directives, inline `<ca>`, `<cert>`, `<key>`, `<tls-auth>`, `<tls-crypt>`, `<tls-crypt-v2>`, `<extra-certs>`, `<auth-user-pass>`):
- **Dropped and reported** in `ignored` (e.g. `"line 7: redirect-gateway"`): scripts and DNS hooks (`up`, `down`, `script-security`, `plugin`, `dhcp-option`, `setenv`, …), `redirect-gateway`, `redirect-private`, `allow-pull-fqdn` (pushed routes must stay dotted quads), routes with a prefix of /1 or shorter (IPv6: shorter than /8), and directives the server sets itself (`dev`, `dev-type`, `auth-user-pass <file>`, `http-proxy*`, `auth-retry`, `pull-filter`).
- **Rejected** with `400` (the message names only the line number and the directive): everything else, e.g. `config`, `log*`, `status`, `management*`, `tls-verify`, `askpass`, `dev tap`, `<connection>`, unknown directives, `ca`/`cert`/`key`/`tls-auth`/`tls-crypt` given as a file path (they must be inline), a `route` whose netmask isn't a strict, contiguous dotted quad (e.g. `255.0.255.0`, `0x0`), a `route-ipv6` that isn't a strict `addr/len` with a prefix of 0–128 (a bare IPv6 address, which OpenVPN would read as /128, is rejected too), and any directive line that, as re-written into `openvpn.conf`, is 255 bytes or longer or has more than 15 parameters (16 tokens including the directive), OpenVPN's own line limits.
- A bare `auth-user-pass` (no inline block) needs `username` and `password` in the request. They are stored in `<id>/auth.txt` (`0600`) and never returned or logged.

The Pi runs `<id>/openvpn.conf`: the sanitized lines plus a server-owned tail (`dev rvpn<id>`, `dev-type tun`, `script-security 1`, `auth-retry none`, `mark 21248` (= `0x5300`; its own tunnel packets are never matched by [policy routes](#policy-routes)), the `pull-filter`s below, and `auth-user-pass`/`http-proxy` lines when set). `openvpn.conf` is regenerated for every stored config at startup, so an upgrade adds new tail lines; a running tunnel picks them up at its next restart.

**HTTP proxy.** Optional per config: OpenVPN reaches its server through `http-proxy <host> <port>`, with optional Basic auth (stored in `<id>/proxy-auth.txt`, `0600`). Host: a DNS name (`[A-Za-z0-9.-]`, ≤ 253 characters) or an IP literal; port 1–65535; username and password 1–256 characters without control characters. A proxy needs a TCP config: every `proto` and `remote … <proto>` must be TCP, else `400 "HTTP proxy needs a TCP config"`. A host so long that the generated `http-proxy` line would exceed OpenVPN's line limit gives `400 "proxy host is too long"`. On `PATCH`, a proxy object replaces the old one completely (send the password again whenever a username is set); `null` removes it.

**Connect / disconnect / state.** `connect` sets `autoconnect` (persisted) and asks systemd to start `/usr/sbin/openvpn --suppress-timestamps --config <VPN_DIR>/<id>/openvpn.conf` as a transient unit (`Type=simple`); a failed unit is reset first. `disconnect` clears `autoconnect` and stops the unit (the server waits up to 10 s for it to go down). Unit names and paths are always server-generated. The state comes from the unit plus the device: `connected` = unit active and `rvpn<id>` has an IPv4; `connecting` = unit activating, or active without an IPv4 yet; `failed` = unit failed (e.g. wrong credentials, server unreachable); otherwise `disconnected`. Any number of configs can be connected at once.

**Persistence.** At startup (bounded to 15 s together with the free-interface pass) and every 30 s, configs with `autoconnect` whose unit isn't running are started, and running units without `autoconnect` are stopped. **Failed units are left alone** (no restart loop on auth errors); connect again by hand. So tunnels come back after a reboot or a server restart. Debugging: `journalctl -u rpi-netmgr-vpn<id>` and `systemctl status rpi-netmgr-vpn<id>`.

**Routing.** A tunnel never becomes the default gateway and never changes DNS. Only **subnet routes** (from the config or pushed by the server) are installed in the main table.
- **Uploaded routes:** the prefix of a `route` comes from its netmask (none = /32 host route); routes with a prefix of /1 or shorter (the default route and the `def1` halves) are dropped and reported in `ignored`. Uploaded `route-ipv6` lines are still validated and kept; those shorter than /8 are dropped. Malformed netmasks and prefixes are rejected (see above). `redirect-gateway`, `redirect-private`, `dhcp-option` and `block-outside-dns` are dropped as well.
- **Pushed options** are limited by these generated lines, in this exact order. OpenVPN checks a pushed line against them as a raw prefix (only leading whitespace skipped, **before** unescaping) and applies the **first** match; a line that matches none is accepted.
  ```
  pull-filter ignore "\""
  pull-filter ignore "'"
  pull-filter ignore "\\"
  pull-filter accept "route-gateway "
  pull-filter accept "route-metric "
  pull-filter accept "route 1"
  pull-filter accept "route 2"
  pull-filter accept "route 3"
  pull-filter accept "route 4"
  pull-filter accept "route 5"
  pull-filter accept "route 6"
  pull-filter accept "route 7"
  pull-filter accept "route 8"
  pull-filter accept "route 9"
  pull-filter ignore "r"
  pull-filter ignore "d"
  pull-filter ignore "b"
  ```
  So:
  - The first character of a pushed line can't be disguised. A `\` or quote inside an option name (`r\edirect-gateway` parses as `redirect-gateway`) can change every character except the first, and a line starting with `"`, `'` or `\` is dropped. The filters therefore key on the first letter.
  - Pushed IPv4 subnet routes are kept only when written plainly: `route`, exactly one space, and a network starting with `1`–`9`. An accept only matches the literal text, so an escaped variant (`rout\e 0.0.0.0 …`) never matches one. Pushed networks and netmasks must be dotted quads (`allow-pull-fqdn` is never allowed), so a kept route can't be a /0. `route-gateway` and `route-metric` are kept too.
  - Every other pushed option starting with `r`, `d` or `b` is dropped, escaped or not. That covers `redirect-gateway`/`redirect-private`, other `route` lines (`route 0…`, extra spaces or tabs), **all pushed IPv6 routes** (`route-ipv6`), and DNS settings (`dhcp-option`, `dns`, `block-outside-dns`). Harmless ones such as `route-delay`, `register-dns`, `rcvbuf` and `block-ipv6` are dropped as well.
  - The options a tunnel needs (`ifconfig`, `ifconfig-ipv6`, `topology`, `ping`, `ping-restart`, `peer-id`, `cipher`, `tun-mtu`, `auth-token`, …) start with other letters and pass unfiltered.

Caveats:
- **Accepted risk:** the VPN server is trusted not to push a single wide IPv4 route (/1–/7, e.g. `128.0.0.0 128.0.0.0` = `128.0.0.0/1`). OpenVPN's filters only match prefixes, so such a route passes and would take over that part of the address space in the main table.
- Routes from two tunnels can overlap; the most recently connected one wins in the main table.
- A tunnel that only gets an IPv6 address stays `connecting` (the state needs an IPv4).
- Sending traffic through a tunnel (hotspot clients, LAN devices, the Pi itself) is done with [policy routes](#policy-routes).

### Hotspot

A **free** Wi-Fi interface (see [Freeing a Wi-Fi interface](#freeing-a-wi-fi-interface)) can run an access point. HTTP only (a free interface implies another uplink).

**Local only.** Each hotspot gets its own subnet `10.42.<k>.0/24` with the Pi at `10.42.<k>.1`, where `k` is the lowest of 1–254 not used by another hotspot config (assigned when the config is created, then fixed). NetworkManager's shared mode runs dnsmasq for DHCP and DNS. By default clients reach only the Pi: **nothing is forwarded** from or to a hotspot interface (no internet, no LAN). A [policy route](#policy-routes) with a hotspot source lets exactly its matching flows out (and their replies back in), only while that route is enabled. Nothing can open a connection *to* a hotspot client from another network: NetworkManager's shared mode rejects new flows into the hotspot. If the uplink LAN itself uses `10.42.<k>.0/24`, the subnets collide (rare; the subnet isn't editable).

**NetworkManager profile.** One profile per interface, id `rpi-netmgr-hotspot-<iface>`, created over D-Bus and updated in place afterwards (no duplicates): `802-11-wireless` `mode=ap`, `ssid`, `band=bg|a`, `hidden`; `802-11-wireless-security` `key-mgmt=wpa-psk`, `psk`, `proto=rsn`, `pairwise=ccmp`, `group=ccmp`, `pmf=1` (disabled, needed for brcmfmac); `ipv4` `method=shared` with `address-data` `10.42.<k>.1/24`; `ipv6` `method=disabled`; `interface-name=<iface>`, `autoconnect=false`. It is activated with `ActivateConnection` on the device. Settings: SSID 1–32 bytes, WPA2 password always required (8–63 printable ASCII or 64 hex), band `2.4` (default) or `5`, hidden flag. The password is never logged.

**Isolation with nftables.** The server renders the complete ruleset of its own table `inet rpi_netmgr_hotspot` into `HOTSPOT_DIR/firewall.nft` (`0600`) and asks systemd to run `/usr/sbin/nft -f <file>` as the transient oneshot unit `rpi-netmgr-hotspot-fw.service`, waiting for the job result (the server itself spawns no process). The table drops all forwarding from and to every hotspot interface (`forward` hook, priority -150; a drop is final, so NetworkManager's own NAT rules can't forward hotspot traffic) unless a policy route allows the packet *now* (chain `route_allowed`): an original-direction packet must carry a current route packet mark (`mark & 0xff00 == 0x5200`, set by the routes table's `rt_mark_pre` chain), and a reply must belong to a flow with conntrack mark `0x5252`. So disabling, deleting or changing a route stops its existing hotspot flows from their next packet on, and untracked or invalid packets are dropped. It also drops all traffic from blocked MACs (`prerouting`, by source MAC). With no hotspot on, the file only removes the table. Only validated interface names and canonical MACs go into the file. Order: **on** = firewall first, then activation; **off** = deactivation (waited for, up to 5 s) first, then firewall. While any hotspot is on, the firewall is re-loaded every 30 s, so a reboot or a flush (e.g. `nftables.service` restart) is repaired within 30 s. Without `/usr/sbin/nft`, turning a hotspot on returns `503`.

**Clients.** Connected stations come from wpa_supplicant over D-Bus (`fi.w1.wpa_supplicant1`, `Stations`), falling back to complete `/proc/net/arp` entries on the interface. IPs and hostnames come from NetworkManager's dnsmasq lease file `/var/lib/NetworkManager/dnsmasq-<iface>.leases` (at most 64 KiB read). The list is connected ∪ leased ∪ blocked, one row per MAC. **Block** drops all IP traffic from that MAC, DHCP included (at most 64 per hotspot); the device may stay associated, because NetworkManager's AP mode has no real "kick".

**Interface rules.**
- A hotspot only turns on while its interface is free: otherwise `409 conflict: interface is not free`.
- While a hotspot is on, its interface stays free: `POST /wifi/{iface}/unfree`, `…/connect` and `…/free` (and the BLE equivalents) return `409 {"error":"conflict: hotspot is on"}` (BLE: `conflict`). Turn the hotspot off first. The 30 s free-interface pass leaves such an interface alone.
- A hotspot step, a connect and a free/unfree on the same interface exclude each other (`409 busy: …`).
- The config is kept when the hotspot is turned off or the interface is used again; `DELETE` removes it.

**Persistence.** The on/off state is stored in `HOTSPOT_DIR/config.json`. At startup (after the free-interface pass, within the same 15 s bound) and every 30 s, the server re-loads the firewall and re-activates every enabled hotspot whose interface is present, free, not busy and not up (the last error shows in `error`). Absent or not-free interfaces are never touched; failures are logged at `warn`. Debugging: `journalctl -u rpi-netmgr-hotspot-fw`, `sudo nft list table inet rpi_netmgr_hotspot`, `nmcli connection show rpi-netmgr-hotspot-<iface>`.

Caveat: while a hotspot is active, NetworkManager's shared mode sets `net.ipv4.ip_forward=1` globally. The drop rules only cover hotspot interfaces; other forwarding on the Pi is unchanged by this feature.

### Policy routes

An ordered list of up to **32** routes (HTTP only). Each says: traffic from these **sources** to these **destinations** goes **via** a VPN tunnel (`rvpn<id>`), an uplink interface (through its gateway), or is **blocked**. The list is matched top to bottom; the **first match wins**. Sources and destinations are resolved live on every reconcile:
- **This Pi**: traffic the Pi itself creates. Can't be mixed with other sources in one route.
- **Hotspot `<iface>`** / **All hotspots** (sources only): the enabled hotspots' `10.42.<k>.0/24` subnets on their interfaces.
- **Local network `<iface>`**: the IPv4 subnet of that interface (devices on it that use the Pi as their gateway).
- **Internet** (destination): any IPv4 address except the Pi's own connected subnets (all interfaces, hotspots included), `127.0.0.0/8`, multicast and broadcast, so a "This Pi → Internet" route doesn't cut the Pi off from its LAN or hotspots.
- **CIDR**: `a.b.c.d` or `a.b.c.d/1–32`, normalized to its network (`/0` is rejected: use Internet). A CIDR **source** never matches packets that enter through a hotspot from outside that hotspot's own subnet, so a hotspot client can't spoof its way into another route.

**No hotspot destination.** Hotspot clients can't be reached from other networks: NetworkManager's shared mode rejects every new flow into a hotspot, and that reject is final, so a route can't open it. A hotspot destination is refused with `400`. A CIDR destination that overlaps `10.42.0.0/16` won't reach hotspot clients either.

Validation: 1–8 sources and 1–8 destinations without duplicates, names 1–64 characters, unique (case-insensitive), VPN id 1–16 (whether it exists is checked at reconcile time), interface targets can't be `rvpn*`, `dns` a unicast IPv4 (not `0.0.0.0`, broadcast or `127/8`). A route whose VPN or hotspot was deleted stays stored with status `error`.

**Kill switch** (per route, on by default; ignored for Block): while the target is down, matching traffic is dropped. Off: it falls back to the Pi's normal routing (hotspot clients are still forwarded).

**DNS** (only routes with the Internet destination and `dns` set): hotspot clients' queries to their gateway `10.42.<k>.1:53` and the Pi's own outgoing port-53 traffic (This Pi routes, not to `127/8` or a local address) are DNAT-ed to `dns` and then routed like the rest of the route. For This Pi the redirect only applies while the route's target is up (the first such route), so the Pi's own resolver keeps working while the VPN is down. The app pre-fills `1.1.1.1`.

**How it works on the Pi.** Route `N` (id 1–32) uses fwmark `0x5200|N` and routing table `1000+N`; the route at list position `p` gets the `ip rule` priority `10000+p`.
- **nftables** table `ip rpi_netmgr_routes` (replaced as a whole on every load):
  - `rt_dns_pre` (nat prerouting, -100) and `rt_dns_out` (nat output, -100): the DNS DNAT above (`rt_dns_out` skips OpenVPN's mark and is only rendered while its route's target is up).
  - `rt_mark_pre` (filter prerouting, -90, after DNAT; forwarded sources) and `rt_mark_out` (route output, -90; This Pi): skip replies (`ct direction reply`), packets to the Pi itself (`fib daddr type local`) and OpenVPN's own packets (`meta mark 0x5300`); `rt_mark_pre` then skips, per enabled hotspot, packets entering it with a source outside its subnet (`iifname "<hs>" ip saddr != <subnet> return`; never marked); then per enabled route in order `<src> <dst> meta mark set 0x52NN ct mark set 0x5252 return`, or `drop` for Block.
  - `rt_forward` (filter forward, -160): accepts marked packets. The hotspot table's `route_allowed` chain lets a hotspot's original-direction packets through only with such a current packet mark, and replies only with ct mark `0x5252`. `rt_postnat` (nat postrouting, 100): masquerades them. `rt_guard` (filter postrouting, 0): for each kill-switch route, drops its mark leaving through any device but the target (the real kill switch, independent of route timing).
- **ip** (`ip -force -batch`): first `rule flush priority P` for 10000–10031 and a flush of tables 1001–1032, then per active VPN/interface route `rule add priority 10000+p fwmark 0x52NN/0xffff lookup 10NN` and the table: `default dev rvpn<id>`, or `default via <gw> dev <iface>` plus the interface subnet (`default dev <iface>` without a gateway); with the kill switch also `unreachable default metric 4294967295`, so the lookup never falls through to `main`.
- **sysctl**: while at least one route is enabled, `net.ipv4.ip_forward=1` and `net.ipv4.conf.all.rp_filter=2` (loose). Set once per server start; a forced pass re-runs it only if `/proc/sys/net/ipv4/ip_forward` or `/proc/sys/net/ipv4/conf/all/rp_filter` no longer reads `1` / `2`. Before the first change, the values found are recorded once in `ROUTES_DIR/sysctl-original.json` (see [Reset](#reset)). Never turned off again, except by a reset with `forwarding` (NetworkManager's shared mode needs forwarding too).
- **Loading** (the server spawns no process): systemd transient oneshot units over D-Bus, in this order, each waited for (up to 8 s): `rpi-netmgr-routes-sysctl.service` (`/usr/sbin/sysctl -w …`), `rpi-netmgr-routes-fw.service` (`/usr/sbin/nft -f ROUTES_DIR/routes.nft`), `rpi-netmgr-routes-ip.service` (`/usr/sbin/ip -force -batch ROUTES_DIR/routes.ip`). The argv is fixed; files are rendered only from parsed values (addresses, validated interface names, ids). Default gateways come from `/proc/net/route` (at most 64 KiB).

**Reconcile.** At startup (after the hotspot and VPN pass, bounded to 15 s, forced) and every **5 s** in its own loop (each pass bounded to 30 s), the routes are rendered against the live state and only changed files are loaded; every 30 s the load is forced while a route is enabled, which repairs an external `nft flush ruleset` or `ip rule flush`. Every API change reconciles immediately; if that fails, the change is still saved, the response is still 2xx, and the route shows `error` with the reason in `detail`. A load that failed is not retried every 5 s: the same error is reported until the routes change, or until the next forced pass (30 s); the route's `detail` then ends with "(retried when the routes change or on the next full refresh)" (this hint is not part of the logged error). The loop logs a failure only when its message changes, and logs once when loading works again. Debugging: `journalctl -u rpi-netmgr-routes-fw -u rpi-netmgr-routes-ip -u rpi-netmgr-routes-sysctl`, `sudo nft list table ip rpi_netmgr_routes`, `ip rule`, `ip route show table 10NN`.

**Limits.**
- **IPv4 only.** IPv6 is neither routed nor blocked by routes: a possible leak for LAN and This Pi sources (hotspots have IPv6 disabled).
- **LAN sources** only work for devices that use the Pi as their gateway (set it as the default gateway on the device or in the router's DHCP).
- **LAN devices' DNS is not intercepted** (their queries don't pass through the Pi): set their DNS server yourself.
- A tunnel that comes up is used within about **5 s**; until then kill-switch traffic is dropped.
- Tunnels that were **already running** before the upgrade lack OpenVPN's `mark`: disconnect and connect them once (or reboot), otherwise a This Pi route could catch the tunnel's own packets.
- **Deadlock (This Pi → Internet via VPN):** OpenVPN's lookup of a hostname `remote` is ordinary Pi traffic, not marked as the tunnel's. While the VPN is really down, the DNS redirect is off, but with the kill switch **on** a lookup to a resolver outside the Pi's own subnets (e.g. `8.8.8.8` in `/etc/resolv.conf`) is still blocked, so the tunnel can't come up. Worse, with **`persist-tun`** in the config, `rvpn<id>` keeps its address while OpenVPN reconnects: the route still counts as "up", the DNS redirect stays on, and the lookup goes into the dead tunnel, even with the kill switch off. For VPNs used by This Pi routes, use an **IP address** for `remote` and avoid `persist-tun`.
- This Pi routes with Block, or with the kill switch on while the target is down, can cut the Pi's own internet. Replies to incoming connections (the app's HTTP API) and LAN/hotspot traffic are never affected.

### Reset

Reverts what the app changed on the Pi, per category (HTTP only; the app's **Reset Pi…** page, all categories checked by default). `POST /reset` starts it as a background job (stopping VPNs and hotspots can take longer than the 30 s HTTP timeout) and `GET /reset` reports the current `step` and, at the end, the report. Only one reset runs at a time (a second `POST` → `409`).

**Categories, in this order** (best effort: a failing category doesn't stop the others; each reports `ok`, `partial`, `failed` or `skipped`, a `detail` and how many items were `removed`):
1. **routes**: deletes every policy route, then **always** loads the empty state: the `ip rpi_netmgr_routes` nft table is removed, and every rule priority 10000–10031 and table 1001–1032 is flushed, even when nothing was stored or loaded by this process.
2. **hotspots**: turns off and deletes every stored hotspot (its profile and config), deletes every leftover NetworkManager profile named `rpi-netmgr-hotspot-*`, and removes the `inet rpi_netmgr_hotspot` table.
3. **vpns**: stops all 16 units `rpi-netmgr-vpn1..16` (stored or not; a missing unit counts as stopped) and deletes every config directory, credentials included.
4. **free**: makes every freed interface usable again (autoconnect back on). Runs after the hotspots, because unfreeing is refused while a hotspot is on.
5. **wifi**: deletes the Wi-Fi client profiles **joined through the app**: profiles created from now on carry the NetworkManager tag `user.data` `rpi-netmgr.created=1`; older ones are matched only when their `connection.id` is exactly `"<ssid> (<interface-name>)"` (the format the app has always used) for their own SSID and bound interface. **Profiles that are active right now are kept** and reported as `kept: in use: <ssid>` (status `partial`), so the app never cuts off its own connection. Remove such a profile by hand if needed (`nmcli connection delete <id>`).
6. **forwarding**: restores `net.ipv4.ip_forward` and `net.ipv4.conf.all.rp_filter` (see the rule below). Needs **routes** in the same request (`400` otherwise; enabled routes need forwarding) and is `skipped` unless the routes step was `ok` in this run.

**Not reset:** the API token, phones paired over BLE (they stay paired; their BlueZ bonds remain), wired/Ethernet profiles, Wi-Fi profiles created outside the app (e.g. in Raspberry Pi Imager or with `nmcli`), and anything else on the OS.

**The sysctl rule.** Before the routes feature changes `ip_forward` / `rp_filter` for the first time, it records the values it found in `ROUTES_DIR/sysctl-original.json` (`0600`, written once, never overwritten): `{"ip_forward":0|1,"rp_filter":0|1|2}`, or `{"unknown":true}` if they already were `1` / `2` (then it can't be told whether the app or something else, e.g. Docker or NetworkManager's shared mode, set them). A reset with `forwarding` runs `sysctl -w net.ipv4.ip_forward=<n> net.ipv4.conf.all.rp_filter=<n>` as the oneshot unit `rpi-netmgr-routes-sysctl.service` only for a **known, in-range** record (the integers are rendered by the server), then deletes the record. An unknown or missing record is `skipped` with "original values unknown; left as is": a blind `ip_forward=0` would break Docker and other routers on the Pi. **A Pi that ran the routes feature before this version reports "original unknown"** (the values were already `1` / `2` when the record was first written), until the backend is reinstalled on a Pi with forwarding off.

**Reset gate.** While a reset runs, every other mutating request (`POST`/`PUT`/`PATCH`/`DELETE`) returns `409 {"error":"conflict: reset in progress"}`. Change requests that were already running when the reset was started finish first: the reset waits for them (at most the 30 s HTTP timeout) before its first step, so none can write into a store after it was cleared. The background reconcile loops keep running; they read the now-empty stores. BLE Wi-Fi commands are not gated.

**CLI.** `rpi-netmgr-server reset --all` runs the same reset with every category (Wi-Fi profiles in use are kept here too) without starting HTTP, BLE or the reconcile loops, and exits. Stop the service first (the uninstall helper does). It reads the same environment variables as the service (BLE settings are ignored); the uninstall helper runs it as the transient unit `rpi-netmgr-uninstall-reset.service` with `EnvironmentFile=` and `RuntimeMaxSec=180` (see [Uninstall](#uninstall)). The helper recognizes a binary with this mode by its usage line `usage: rpi-netmgr-server [reset --all]`, so keep that text unchanged. Output on stdout, one JSON object per line: `{"step":"<category>"}` before each step, one CategoryResult per category, then `{"done":true,"failed":bool}`; logs go to stderr. Exit code `0` if no category `failed`, `1` otherwise (also on a setup error or after its internal 170 s timeout), `2` for any other arguments (usage). Only the exact form `reset --all` is accepted.

## BLE GATT contract

The service UUID is also included in the advertisement, with local name `BLE_DEVICE_NAME` (by default the sanitized hostname, so several Pis can be told apart).

The Pi advertises every 100–150 ms instead of BlueZ's default of about 1.28 s. On a Pi 3, Wi-Fi and Bluetooth share one radio and many advertisements get lost, so with the default interval phones often missed the Pi during short scans.

A 128-bit UUID plus flags leaves only about 8 bytes for the name in the advertising packet. BlueZ puts a longer local name in the **scan response**, which phones receive with active scanning (the default on Android and iOS). The derived name is capped at 20 bytes so it fits there. This still needs checking on real hardware with nRF Connect (see the checklist below).

| Characteristic | UUID | Props | Behavior |
|---|---|---|---|
| Service | `a31e6862-9a2c-4234-b5bc-523417029d07` | primary | — |
| Auth | `c995da7b-86ce-4f0a-ab3d-74b4ce7f0ce7` | write (encrypt-write) | App writes PIN as UTF-8. Correct PIN marks this device as authorized. Wrong PIN or lockout returns `NotAuthorized`. |
| Info | `7a1f3e51-1df0-4622-ad4b-8c678091a806` | read (encrypt-read) | Authorized device gets UTF-8 JSON `{"ip":"192.168.1.20","port":8080,"version":"0.1.0"}`. Unauthorized gets `NotAuthorized`. Honors the read `offset` (long reads at small MTU). |
| Changed | `6aca32c7-3df0-47be-80b1-e9451d2a4880` | notify | Sends a 4-byte LE `u32` counter, bumped whenever the computed info changes. |
| Token | `0dc1b7a4-cc59-477e-b9c6-7e294d73d4d4` | read (encrypt-read) | Authorized device gets the HTTP API token as UTF-8 (64 hex chars). Unauthorized gets `NotAuthorized`. Honors the read `offset`. |
| WifiCommand | `beca2b18-bfaa-4155-acaf-9545ec06f48c` | write (encrypt-write) | Authorized device writes a JSON command (max 512 B, long writes allowed). Unauthorized gets `NotAuthorized`. See [Wi-Fi over BLE](#wi-fi-over-ble). |
| WifiResult | `9f0d6784-dd13-4139-8edc-43f71049669c` | read (encrypt-read) | Authorized device gets the result of **its own** last command, UTF-8 JSON ≤ 512 B. Unauthorized gets `NotAuthorized`. Honors the read `offset`. |

Payload details:
- **Info** JSON has exactly these keys: `ip` (dotted IPv4 string, or `null` when no private IP is found), `port` (number), and `version` (backend version string). Example with no IP: `{"ip":null,"port":8080,"version":"0.1.0"}`.
- **Changed** carries **no IP data**, because BlueZ notifications go to every subscriber and can't be filtered per device. The value is a 4-byte little-endian `u32` counter (wraps around). Treat any notification as "re-read Info".
- **Encryption:** Auth, Info, Token, WifiCommand and WifiResult require an encrypted link. The first access triggers "Just Works" bonding: the phone shows a plain "Pair?" prompt with no passkey.

### Client flow (for the mobile app)

1. **Scan** for devices advertising the service UUID `a31e6862-9a2c-4234-b5bc-523417029d07`. The local name is the Pi's sanitized hostname (≤ 20 bytes), `rpi-netmgr` if the hostname is unusable, or `BLE_DEVICE_NAME` when set. Filter by the service UUID, not by the name.
2. **Connect** and discover services.
3. **Bond.** Accept the system pairing prompt (Just Works). On most platforms the first encrypted write triggers it automatically.
4. **Write the PIN** as UTF-8 bytes to **Auth** (`c995da7b-…`). A `NotAuthorized` error means the PIN is wrong or the device is locked out.
5. **Read Info** (`7a1f3e51-…`). Use a long read if the MTU is small. Parse the JSON. If `ip` is not null, use `http://<ip>:<port>/api/v1/…`.
6. **Read Token** (`0dc1b7a4-…`) and send it as `Authorization: Bearer <token>` on HTTP calls. Re-read it after a `401`.
7. **Subscribe** to **Changed** (`6aca32c7-…`).
8. **On each notification**, re-read Info and update the stored IP/port.
9. If `ip` is null (or the IP isn't reachable from the phone), manage Wi-Fi over BLE (below).

Authorization is tracked per device address. It is cleared when the device disconnects, and expires after 30 minutes as a backstop. After a reconnect, write the PIN again.

### Wi-Fi over BLE

Same operations as the HTTP API, for when the Pi has no reachable IP. The client writes a command to **WifiCommand** and reads the answer from **WifiResult**. Request on Android an MTU of 517 so a 512-byte command fits in one write; with a smaller MTU, use a long (prepared) write and long reads.

**Commands** (UTF-8 JSON object, max 512 B):

| Command | Meaning |
|---|---|
| `{"op":"status"}` | All interfaces (same Interface shape as `GET /network`), paged |
| `{"op":"scan","iface":"wlan0"}` | Scan on that interface (same Network shape as `GET /wifi/{iface}/networks`), paged. Takes a few seconds. |
| `{"op":"connect","iface":"wlan0","ssid":"Home","password":"…"}` | Start switching that interface. `"password":null` (or omitted) for an open network. Unfrees a free interface first. |
| `{"op":"free","iface":"wlan0"}` | Free that interface (same as `POST /wifi/{iface}/free`, same checks and [safety rule](#freeing-a-wi-fi-interface)) |
| `{"op":"unfree","iface":"wlan0"}` | Use that interface again (same as `POST /wifi/{iface}/unfree`) |
| `{"op":"page","page":1}` | Page `n` (0-based) of this device's last paged result (status or scan) |

Status items carry `"free":bool` like `GET /network`.

**Results** (UTF-8 JSON, each ≤ 512 B):

| Situation | WifiResult value |
|---|---|
| Nothing written yet | empty (0 bytes) |
| Command still running | `{"op":"scan","ok":true,"pending":true}` |
| Paged success (status, scan, page) | `{"op":"scan","ok":true,"page":0,"pages":3,"data":[…]}` (`op` is the original `status`/`scan`, also for `page` commands) |
| Connect started | `{"op":"connect","ok":true,"page":0,"pages":1,"data":{"operation":{"state":"connecting","ssid":"Home","error":null,"reverted":false}}}` |
| Free / unfree done | `{"op":"free","ok":true,"page":0,"pages":1,"data":{"interface":{"name":"wlan0","kind":"wifi","state":"disconnected","ssid":null,"signal":null,"ipv4":null,"operation":null,"free":true}}}` (`op` is `free` or `unfree`; `interface` is the Interface shape). Single page: it doesn't replace the pages of the last status/scan. |
| Failure | `{"op":"scan","ok":false,"error":"<code>"}` (`op` is `null` when the command couldn't be parsed) |

Error codes:

| Code | When |
|---|---|
| `invalid_input` | Bad interface name, SSID or password (same rules as HTTP); or a `page` number past the last page |
| `not_found` | Unknown or non-Wi-Fi interface; or `page` with no paged result yet |
| `busy` | A connect, free or unfree already runs on that interface; or this device sent a command while its previous one is still pending (the new command is **not** run) |
| `conflict` | `free` refused by the safety rule: no other non-free Wi-Fi/Ethernet interface is connected with a private IPv4 (HTTP: `409 conflict: no other connected interface`) |
| `unavailable` | NetworkManager isn't reachable; or the free set couldn't be saved (HTTP: 500) |
| `unauthorized` | Reserved (the backend reported an authorization failure) |
| `bad_command` | Invalid JSON, not an object, unknown `op`, or missing/mistyped fields |
| `too_large` | The command is over 512 B, or a list item can't fit in one 512-byte page |

**Writing.** Offset writes are reassembled per device: offset `0` starts a new command (drops anything buffered), offset equal to the bytes buffered so far appends, any other offset fails with ATT `InvalidOffset`. As soon as the buffered bytes form a complete JSON object, the command runs and the buffer is cleared. After a `bad_command`/`too_large` rejection, the remaining fragments of that write are ignored until the next offset-`0` write.

**Polling.** Commands run asynchronously. After a write, read WifiResult until it no longer contains `"pending":true` (e.g. every 300–500 ms; a scan takes a few seconds). Each device has at most one command in flight. A command sent while one is pending is answered with `busy`; the pending command's result replaces that `busy` when it finishes.

**Paging.** List results are split so every page serializes to at most 512 B, including escaping (an SSID with control characters escapes to `\u00XX`, up to 6 bytes per byte). Every item appears on exactly one page, in order. An item too big for a page on its own has the control characters in its strings replaced with U+FFFD. The same applies to the single-page free/unfree result. Worst case for one Interface (15-byte name, 32-byte SSID of control characters, an operation SSID of 32 `"`, longest enum values, `"free":false`): 471 B escaped, 375 B after the replacement, so a status page (≤ 58 B envelope) and a free/unfree result (≤ 437 B) always fit and never fail with `too_large`. At most 128 pages are kept. To read everything: take page 0 from the command's result, then for `page` = 1 … `pages - 1` write `{"op":"page","page":n}` and read WifiResult. `page` commands are answered immediately (no pending state).

**Client flow for Wi-Fi provisioning:**
1. Connect, bond and write the PIN to Auth (see the client flow above).
2. Write `{"op":"status"}`, poll WifiResult until not pending, read all pages. Pick a Wi-Fi interface (e.g. one with `"state":"disconnected"`).
3. Write `{"op":"scan","iface":"wlan0"}`, poll, read all pages. Show the networks.
4. Write `{"op":"connect","iface":"wlan0","ssid":"Home","password":"…"}` (`null` for open networks), poll until not pending. Expect `ok:true` with `"state":"connecting"`, or an error code.
5. Every ~2 s, write `{"op":"status"}` and read it until that interface's `operation.state` is `succeeded` or `failed` (with `error` and `reverted`). Give up after about 45 s.
6. On success, re-read Info (or wait for a Changed notification): `ip` now shows the Pi's new address, and the HTTP API can take over.

**State lifetime and limits.** Command buffer, pending command, result and pages are kept per BLE device and dropped when the device disconnects, is removed, or its authorization is revoked. A result from a command that finishes after that is discarded. At most 16 devices hold command state at once; when full, state of devices that are no longer authorized is dropped, otherwise the write fails with an ATT error. The command bytes (which may contain a password) are never logged and are wiped when the buffer is cleared. Logs show only the device address and the `op`.

### Lockout behavior

- **Per device:** after **5** wrong PINs, the device is locked for **60 s**. Each later lockout doubles the duration, up to **15 min**. While locked, even the correct PIN is rejected with `NotAuthorized`.
- **Global:** at most **20** failed attempts per **5 minutes** across all devices. This stops attackers from bypassing the per-device limit by rotating random BLE addresses. When the global limit is hit, all PIN writes are rejected until the window passes.
- The PIN is compared in constant time.

### Security notes

Just Works bonding encrypts the link but has no MITM protection. The PIN keeps out casual readers. An attacker who actively relays the connection during the first pairing could capture the PIN, then read the API token and change the Pi's Wi-Fi. This is accepted for a home setup: it needs an active attacker in radio range during first pairing. The token itself also travels over plain HTTP on the LAN (see [HTTP API](#http-api)).

## Manual test checklist (nRF Connect)

Requires a Pi with the server running and the nRF Connect app (Android or iOS).

- [ ] `journalctl -u rpi-netmgr -f` (or the foreground output) shows the BLE service registered and no PIN in the logs.
- [ ] In nRF Connect, **Scan**: a device named after the Pi's hostname (or your `BLE_DEVICE_NAME`; `rpi-netmgr` if the hostname is unusable) appears, advertising service `a31e6862-9a2c-4234-b5bc-523417029d07`. Check that the full name shows (it comes from the scan response when it doesn't fit in the advertising packet). With a hostname longer than 20 characters, the name is cut to the first 20 allowed characters.
- [ ] **Connect**: the service shows the Auth, Info, Changed, Token, WifiCommand and WifiResult characteristics with the UUIDs and properties from the table above.
- [ ] **Read Info before auth**: the phone pairs (accept the prompt), then the read fails with an authorization error.
- [ ] **Write a wrong PIN** to Auth (UTF-8 text): the write fails.
- [ ] **Write the correct PIN** to Auth: the write succeeds.
- [ ] **Read Info**: it returns JSON such as `{"ip":"192.168.1.20","port":8080,"version":"0.1.0"}`, and the IP matches `ip -4 addr` on the Pi.
- [ ] **Enable notifications** on Changed. Then change the Pi's IP (e.g. `sudo ip addr add 192.168.1.250/24 dev eth0` with `BLE_IFACE=eth0` after removing the old one, or unplug ethernet so Wi-Fi wins). Within about 5 s a 4-byte notification arrives. Re-reading Info shows the new IP.
- [ ] **Disconnect and reconnect**: reading Info fails again until the PIN is rewritten.
- [ ] **Forget device and re-pair**: delete the bond on the phone (system Bluetooth settings → forget `rpi-netmgr`), then connect again in nRF Connect. Pairing should fail with the default BlueZ config. After running `bluetoothctl remove <phone-addr>` on the Pi (or setting `JustWorksRepairing = confirm`, see Troubleshooting), pairing succeeds, and the PIN + Info read work again.
- [ ] **Lockout**: 5 wrong PINs in a row. Then the correct PIN is rejected for about 60 s, and is accepted after that.
- [ ] **No network**: disconnect all private networks. Info returns `"ip":null`.
- [ ] **Resilience**: `sudo systemctl restart bluetooth`. The HTTP API (`curl http://<pi-ip>:8080/api/v1/health`) keeps responding, and BLE comes back within about 30 s.

### Wi-Fi and HTTP API checklist

Requires NetworkManager (Bookworm+). Get the token on the Pi with `sudo cat /var/lib/rpi-netmgr/api-token`.

- [ ] **Token file**: `sudo ls -ld /var/lib/rpi-netmgr` shows `drwx------ root`, and `sudo ls -l /var/lib/rpi-netmgr/api-token` shows `-rw------- root`. Restarting the service keeps the same token.
- [ ] **No token in logs**: `journalctl -u rpi-netmgr` contains neither the token nor any Wi-Fi password after the steps below.
- [ ] **Auth**: `curl -i http://<pi-ip>:8080/api/v1/network` → `401`; with `-H "Authorization: Bearer <token>"` → `200` with every interface listed.
- [ ] **Token over BLE**: in nRF Connect, after writing the PIN, reading Token returns the same 64 hex chars as the file. Before the PIN, the read fails.
- [ ] **Scan over HTTP**: `curl -H "Authorization: Bearer <token>" http://<pi-ip>:8080/api/v1/wifi/wlan0/networks` lists nearby networks; `…/wifi/eth0/networks` → `404`.
- [ ] **Switch over HTTP** (from a client on **Ethernet**, so the switch doesn't cut it off): `POST /api/v1/wifi/wlan0/connect` with a second network → `202`; a second POST right away → `409`; `GET /network` shows `connecting`, then `succeeded`, and `nmcli device status` shows the new SSID.
- [ ] **Wrong password reverts**: connect `wlan0` to a known network with a wrong password. Within about 30 s the operation is `failed` with `"error":"wrong_password"` (or `timeout`) and `"reverted":true`, and `wlan0` is back on the previous network. `nmcli connection show` has no leftover profile for the failed SSID (unless it existed before).
- [ ] **Multiple WLANs** (USB Wi-Fi dongle as `wlan1`): `GET /network` lists both. Switching `wlan1` doesn't touch `wlan0` (its SSID and IP stay the same), the operation shows only on `wlan1`, and connects on `wlan0` and `wlan1` can run at the same time. Repeat the wrong-password test on `wlan1`: only `wlan1` reverts.
- [ ] **BLE status/scan**: after the PIN, write `{"op":"status"}` to WifiCommand (as UTF-8 text). Reading WifiResult shows `"pending":true` or the result; read again until it isn't pending. Then `{"op":"scan","iface":"wlan0"}`: page 0 arrives after a few seconds; if `pages` > 1, `{"op":"page","page":1}` returns the next page. Every value is ≤ 512 bytes.
- [ ] **BLE connect without network**: disconnect the Pi from every network (`nmcli device disconnect wlan0`, unplug Ethernet). Info shows `"ip":null`. Over BLE, connect `wlan0` to a network; status shows `succeeded`, Changed notifies and Info shows the new IP.
- [ ] **BLE isolation**: with two phones authorized, phone B reading WifiResult never sees phone A's result. After a disconnect and reconnect + PIN, WifiResult is empty.
- [ ] **BLE errors**: write `{"op":"nope"}` → `bad_command`; a 600-byte command → `too_large`; write a command, then a second one before the first is done → `busy`.
- [ ] **NetworkManager down**: `sudo systemctl stop NetworkManager`; `GET /network` → `503` and BLE status → `unavailable`, while `/health` and BLE Info keep working. Start it again afterwards.

### Free interface checklist

Use a client that reaches the Pi over `eth0` (or `wlan1`), not over `wlan0`.

- [ ] **Free wlan0** with `eth0` (or `wlan1`) connected: `curl -X POST -H "Authorization: Bearer <token>" http://<pi-ip>:8080/api/v1/wifi/wlan0/free` → `200` with `"free":true`. `nmcli device status` shows `wlan0` `disconnected`, and `nmcli -f GENERAL.AUTOCONNECT device show wlan0` shows `no`. `GET /network` shows `"free":true` for `wlan0` only. `sudo cat /var/lib/rpi-netmgr/free-ifaces.json` is `{"ifaces":["wlan0"]}`, and `sudo ls -l` on it shows `-rw------- root`. A second POST → `200` again.
- [ ] **Free over BLE**: after the PIN, `{"op":"unfree","iface":"wlan0"}` then `{"op":"free","iface":"wlan0"}` return `ok:true` with `data.interface.free` `false`/`true`. `{"op":"status"}` items carry `"free"`. Every value is ≤ 512 bytes.
- [ ] **Stays free**: `sudo nmcli device set wlan0 autoconnect yes && sudo nmcli device connect wlan0`. Within about 30 s, `wlan0` is disconnected again and autoconnect is `no`. Also `sudo systemctl restart NetworkManager`: `wlan0` stays (or within 30 s goes back to) disconnected.
- [ ] **Reboot**: `sudo reboot`. Afterwards `wlan0` is still disconnected, `GET /network` shows `"free":true`, and the journal shows `free interfaces loaded` with `wlan0`.
- [ ] **Use again**: `POST /api/v1/wifi/wlan0/unfree` → `200` with `"free":false`. Within a few seconds NetworkManager reconnects `wlan0` to its saved network, the file no longer lists `wlan0`, and after a reboot it is still in normal use.
- [ ] **Connect unfrees**: free `wlan0`, then `POST /wifi/wlan0/connect` to a known network → `202`; `wlan0` connects and shows `"free":false`.
- [ ] **Refusal**: with `wlan0` the only connected interface (unplug Ethernet, disconnect `wlan1`; use BLE or a client on `wlan0`): HTTP free → `409 {"error":"conflict: no other connected interface"}`, BLE free → `{"op":"free","ok":false,"error":"conflict"}`, and `wlan0` stays connected. With `wlan1` connected but itself free, freeing `wlan0` is still refused. `POST /wifi/eth0/free` → `404`.
- [ ] **Free the client's path**: from a phone on the same Wi-Fi as `wlan0` with `eth0` up, free `wlan0` in the app. The HTTP response may be lost; the app re-reads Info over BLE and continues on the `eth0` IP.

### OpenVPN checklist

Requires `sudo apt install openvpn` and at least one working `.ovpn` (ideally one TCP config, one UDP config and one that uses `auth-user-pass`). `T` = `-H "Authorization: Bearer <token>"`, base `http://<pi-ip>:8080/api/v1`.

- [ ] **Not installed**: before installing openvpn, `GET /vpn` → `"openvpn_installed":false`; uploading works, `POST /vpn/{id}/connect` → `503`. After `sudo apt install openvpn`: `true`.
- [ ] **Upload**: `POST /vpn` with `{"name":"Home","config":"<file content>"}` → `201`, state `disconnected`, `device` `rvpn1`. `sudo ls -lR /var/lib/rpi-netmgr/vpn` shows `drwx------` dirs and `-rw-------` files; `openvpn.conf` ends with the server-owned tail (`dev rvpn1`, `pull-filter ignore "\""`, …, `pull-filter ignore "b"`).
- [ ] **Sanitizing**: a config with `redirect-gateway def1`, `dhcp-option DNS 1.1.1.1`, `up /tmp/x.sh` → `201` with those lines in `ignored` and absent from `openvpn.conf`. A config with `management 0.0.0.0 7505` or `ca /etc/ca.crt` → `400` naming only the line and directive. A config without `remote` → `400`.
- [ ] **Limits**: a second upload with the same name (any case) → `409 conflict: …`; a 17th config → `409`; a body over 512 KiB → `413`; malformed JSON → `400` with a generic message.
- [ ] **Credentials**: a config with a bare `auth-user-pass` without `username`/`password` → `400`; with them → `201` and `"username"` set. `auth.txt` is `0600`; no response and no `journalctl -u rpi-netmgr` line contains the password.
- [ ] **Connect**: `POST /vpn/1/connect` → `202`; `GET /vpn` goes `connecting` → `connected` with an `ipv4`. `ip addr show rvpn1` has that IP; `systemctl status rpi-netmgr-vpn1` is active; `ps` shows `/usr/sbin/openvpn --suppress-timestamps --config /var/lib/rpi-netmgr/vpn/1/openvpn.conf`.
- [ ] **No default route, no DNS**: with a test server whose config pushes `redirect-gateway def1` and `dhcp-option DNS 1.1.1.1` (plain), then again with escaped variants such as `push "r\\edirect-gateway def1"` (the client receives `r\edirect-gateway def1`): while connected, `ip route show default` still shows only the Pi's original default route (no `0.0.0.0/1` or `128.0.0.0/1` via `rvpn1` in `ip route`), `ip -6 route show default` is unchanged, `ip route` only has the pushed plain subnet routes via `rvpn1`, no pushed `route-ipv6` appears in `ip -6 route`, and `/etc/resolv.conf` (or `resolvectl status`) is unchanged.
- [ ] **Several at once**: connect a second config; both are `connected` with their own `rvpnN`; the Pi stays reachable on its LAN IP.
- [ ] **Disconnect**: `POST /vpn/1/disconnect` → `200`, `disconnected`; `rvpn1` is gone and `systemctl status rpi-netmgr-vpn1` reports the unit as not loaded or inactive (not failed).
- [ ] **Failed**: a config with wrong credentials (or an unreachable server that makes openvpn exit) shows `failed` and is **not** restarted by the 30 s reconciler; connecting again retries.
- [ ] **HTTP proxy**: on a TCP config, `PATCH /vpn/1` with `{"proxy":{"host":"<proxy>","port":3128}}` → `200`; if connected, the tunnel restarts and connects through the proxy (proxy access log). With Basic auth (`username`/`password`) it also works and `proxy-auth.txt` is `0600`. On a UDP config → `400 HTTP proxy needs a TCP config`. `{"proxy":null}` removes it.
- [ ] **Edit**: `PATCH` with only `{"name":"Office"}` keeps credentials and proxy; `{"credentials":null}` removes them (and is `400` if the config needs them).
- [ ] **Reboot**: with one config connected and one disconnected, `sudo reboot`. Afterwards the first is `connected` again and the second stays down. `sudo systemctl restart rpi-netmgr` doesn't drop the running tunnels.
- [ ] **Delete**: `DELETE /vpn/1` on a connected config → `204`; the unit is stopped, `/var/lib/rpi-netmgr/vpn/1` is gone, and the next upload reuses id 1. `DELETE /vpn/0`, `/vpn/17` and `/vpn/abc` → `404`.
- [ ] **Busy**: requests on the same config that overlap (e.g. a `DELETE /vpn/1` sent while a `PATCH` restart of config 1 is still running) → the later one gets `409 busy: …`; requests on different configs never block each other.

### Hotspot checklist

Requires `sudo apt install nftables`, a free Wi-Fi interface (here `wlan1`, a USB dongle; `wlan0` works the same) and a client that reaches the Pi over `eth0` or `wlan0`. `T` = `-H "Authorization: Bearer <token>"`, base `http://<pi-ip>:8080/api/v1`.

- [ ] **No nftables**: before installing it, `GET /hotspot` → `"firewall_available":false`; `POST /hotspot/wlan1/enable` → `503`. After `sudo apt install nftables`: `true`.
- [ ] **Configure**: `PUT /hotspot/wlan1` with `{"ssid":"PiNet","password":"secret123"}` → `200`, `"enabled":false`, `"subnet":"10.42.1.0/24"`. `sudo ls -l /var/lib/rpi-netmgr/hotspot` shows `-rw-------` files. A 7-character password → `400`; malformed JSON → `400` with the generic message (no password echoed). `PUT /hotspot/eth0` → `404`.
- [ ] **Not free**: with `wlan1` in normal use, `POST /hotspot/wlan1/enable` → `409 conflict: interface is not free`.
- [ ] **AP comes up**: free `wlan1`, then `POST /hotspot/wlan1/enable` → `202` (`starting`); `GET /hotspot` turns `on` within a few seconds. A phone sees `PiNet` (WPA2) and joins with the password. `nmcli connection show` has exactly one `rpi-netmgr-hotspot-wlan1`; `sudo nft list table inet rpi_netmgr_hotspot` shows the forward drops for `wlan1`; `journalctl -u rpi-netmgr-hotspot-fw` shows a successful run.
- [ ] **Client address**: the phone gets `10.42.1.x`, can open `http://10.42.1.1:8080/api/v1/health`, and `GET /hotspot/wlan1/clients` lists it as connected with IP and hostname; `clients_connected` is 1.
- [ ] **No internet from the client**: on the phone (mobile data off), any website and `ping 1.1.1.1` fail; LAN hosts behind `eth0` are unreachable too.
- [ ] **Busy and conflicts**: while on, `POST /wifi/wlan1/unfree`, `…/connect` and `…/free` → `409 conflict: hotspot is on`; the app disables those buttons.
- [ ] **Block**: `POST /hotspot/wlan1/clients/<phone-mac>/block` → `200` with `"blocked":true`; the phone loses all traffic to the Pi, and after forgetting and rejoining the network it gets **no DHCP lease**. `…/unblock` restores it. `…/clients/zz:zz/block` → `400`.
- [ ] **Settings change**: `PUT` a new SSID while on → the AP restarts with the new SSID. Band `"5"` on a Pi with a country code set → the AP comes up on 5 GHz (otherwise `failed` with an `error`). `"hidden":true` → the SSID isn't broadcast but joining by name works.
- [ ] **Survives reboot**: `sudo reboot` with the hotspot on → it comes back (`on`), the firewall table exists again, and the phone rejoins with no internet.
- [ ] **Flush is repaired**: `sudo nft flush ruleset` (or `sudo systemctl restart nftables`) → within 30 s the `rpi_netmgr_hotspot` table is back.
- [ ] **Disable / delete**: `POST /hotspot/wlan1/disable` → `200` `off`; the AP disappears, the table is gone, `wlan1` stays free and the config stays. `DELETE /hotspot/wlan1` → `204`; the profile and the config are gone.
- [ ] **No secrets in logs**: `journalctl -u rpi-netmgr` contains no hotspot password.

### Policy routes checklist

Requires `sudo apt install iproute2 nftables procps`, a working VPN config (id 1, `rvpn1`; reconnect it once after the upgrade so its `openvpn.conf` with `mark` is used), a hotspot on `wlan1` with a phone joined, and a client that reaches the Pi over `eth0` or `wlan0`. `T` = `-H "Authorization: Bearer <token>"`, base `http://<pi-ip>:8080/api/v1`. On the phone, turn mobile data off.

- [ ] **Tools**: `GET /routes` → `"available":true` (`false` if one of `/usr/sbin/ip`, `nft`, `sysctl` is missing).
- [ ] **iproute2 syntax**: on the Pi, `sudo ip rule flush priority 10031` exits 0 (the batch depends on it), and `sudo ip -force -batch /var/lib/rpi-netmgr/routes/routes.ip` succeeds after a route exists.
- [ ] **Hotspot → Internet via VPN**: `POST /routes` `{"name":"HS via VPN","sources":[{"type":"hotspot","iface":"wlan1"}],"destinations":[{"type":"internet"}],"via":{"type":"vpn","id":1},"dns":"1.1.1.1"}` → `201`, status `active`. On the phone, a "what is my IP" site shows the VPN's exit IP; `sudo nft list chain ip rpi_netmgr_routes rt_mark_pre` has the route's rule; `ip rule` shows `10000: from all fwmark 0x5201/0xffff lookup 1001`; `ip route show table 1001` has `default dev rvpn1` and the `unreachable` route.
- [ ] **Hotspot DNS**: on the phone, name lookups work; `sudo tcpdump -ni rvpn1 port 53` shows the queries going to `1.1.1.1` through the tunnel (none on the uplink).
- [ ] **Kill switch on**: `POST /vpn/1/disconnect` → within 5 s the route is `waiting` and the phone has **no** internet (nothing leaks via the uplink: `sudo tcpdump -ni eth0 host <phone-ip-or-any-public-ip>` stays empty). Connect the VPN again → internet via the VPN within about 5 s.
- [ ] **Kill switch off**: `PUT /routes/1` with the same body plus `"kill_switch":false`, VPN down → the phone's internet goes out through the Pi's normal uplink; VPN up again → back through the tunnel.
- [ ] **This Pi via VPN**: a route `{"sources":[{"type":"this_pi"}],"destinations":[{"type":"internet"}],"via":{"type":"vpn","id":1},"kill_switch":false}` → `curl https://ifconfig.me` on the Pi shows the VPN's exit IP; the tunnel itself stays up (its own packets carry mark `0x5300` and are skipped).
- [ ] **This Pi DNS follows the target**: with that route plus `"dns":"1.1.1.1"` and the VPN up, `sudo nft list chain ip rpi_netmgr_routes rt_dns_out` has the DNAT rule; disconnect the VPN → within 5 s the rule is gone and `getent hosts example.com` on the Pi uses the normal resolver.
- [ ] **Deadlock note**: with the kill switch on, `dns` set, a hostname `remote` and a public resolver in `/etc/resolv.conf`, disconnect and connect the VPN → it may stay `connecting` (documented). With `persist-tun` in the config, kill the openvpn process so it reconnects → the lookup goes into the dead tunnel (documented). With an IP `remote` and no `persist-tun`, it connects.
- [ ] **Block**: a route `{"sources":[{"type":"hotspot","iface":"wlan1"}],"destinations":[{"type":"cidr","cidr":"1.1.1.1"}],"via":{"type":"block"}}` moved to the top with `PUT /routes/order` → `ping 1.1.1.1` from the phone fails, other sites still work. Reorder it below the VPN route → the first match wins and `1.1.1.1` works again.
- [ ] **Disable stops existing hotspot flows**: start a long download (or `ping -t 1.1.1.1`) on the phone through the VPN route, then `POST /routes/1/disable` → it stops at once (no new packets on `rvpn1` or the uplink: the hotspot's `route_allowed` drops unmarked original packets); `…/enable` → new connections work again.
- [ ] **No spoofing out of a hotspot**: with a route `{"sources":[{"type":"cidr","cidr":"192.168.1.0/24"}],"destinations":[{"type":"internet"}],"via":{"type":"vpn","id":1}}` and the hotspot route disabled, a hotspot client that sends packets with a source in `192.168.1.0/24` (e.g. `sudo ip addr add 192.168.1.99/32 dev wlan0` on a Linux laptop joined to the hotspot, then `ping -I 192.168.1.99 1.1.1.1`) gets nothing through (`sudo tcpdump -ni rvpn1` stays empty).
- [ ] **Hotspot destination refused**: `POST /routes` with `"destinations":[{"type":"hotspot","iface":"wlan1"}]` → `400` ("hotspot clients can't be reached from other networks…").
- [ ] **LAN source**: set a LAN laptop's default gateway to the Pi; a route `{"sources":[{"type":"local_network","iface":"eth0"}],"destinations":[{"type":"internet"}],"via":{"type":"vpn","id":1}}` → the laptop's public IP is the VPN's. A laptop that doesn't use the Pi as gateway is unaffected.
- [ ] **App still reachable**: with all routes above enabled (including This Pi with the kill switch on and the VPN down), the app on the LAN and on the hotspot (`http://10.42.1.1:8080`) still reaches the API, and SSH to the Pi still works.
- [ ] **Flush is repaired**: `sudo nft flush ruleset` and `sudo ip rule flush priority 10000` → within 30 s the `rpi_netmgr_routes` table, the hotspot table and the `ip rule` are back.
- [ ] **Survives reboot**: `sudo reboot` → routes come back `active` once the VPN reconnects.
- [ ] **Errors**: `POST /routes` with a duplicate name → `409`; a 33rd route → `409`; `{"type":"cidr","cidr":"0.0.0.0/0"}` → `400`; `this_pi` mixed with a hotspot source → `400`; malformed JSON → `400` with the generic message; `PUT /routes/order` with a missing id → `400`; `DELETE /routes/0`, `/routes/33`, `/routes/abc` → `404`. Delete VPN 1 → its routes show `error` ("VPN 1 …"), and with the kill switch on their traffic stays blocked.
- [ ] **Disable / delete**: `POST /routes/1/disable` → `disabled`, its rule and table are gone; `DELETE /routes/1` → `204`. With no route left, the nft table is removed.

### Reset and uninstall checklist

Not yet verified on hardware. Set up first: two policy routes, a hotspot on `wlan1` (on), a VPN connected, `wlan1` free, a network joined through the app on `wlan0` (the one the app uses) and another app-joined profile that is not active, plus one Wi-Fi profile made by hand (`nmcli`). `T` and base as above.

- [ ] **Tag**: join a network through the app, then `nmcli -f user.data connection show "<ssid> (wlan0)"` shows `rpi-netmgr.created = 1` (needs NetworkManager ≥ 1.8).
- [ ] **Validation**: `POST /reset` `{}` → `400`; `{"forwarding":true}` → `400`; `{"routes":true,"forwarding":true}` with `Content-Type` missing → `415`.
- [ ] **Start and gate**: `POST /reset` with all six `true` → `202`, `state` `running`; at once `POST /routes` (any body) → `409 {"error":"conflict: reset in progress"}`; `GET /routes` → `200`; a second `POST /reset` → `409`.
- [ ] **Progress**: `GET /reset` every second shows `step` moving routes → hotspots → vpns → free → wifi → forwarding, then `done` with all six categories, `started_at` / `finished_at` set.
- [ ] **Routes**: `sudo nft list table ip rpi_netmgr_routes` → no such table; `ip rule` has no priority 10000–10031; `ip route show table 1001` is empty.
- [ ] **Hotspots**: the AP is gone, `nmcli connection show | grep rpi-netmgr-hotspot` is empty, `sudo nft list table inet rpi_netmgr_hotspot` → no such table. A profile created by hand as `nmcli connection add type wifi ifname wlan1 con-name rpi-netmgr-hotspot-wlan1 ssid x mode ap` beforehand (without a stored hotspot) is deleted too.
- [ ] **VPNs**: `systemctl list-units 'rpi-netmgr-vpn*'` shows nothing running, `/var/lib/rpi-netmgr/vpn` holds no config directories.
- [ ] **Free**: `wlan1` is no longer free (`GET /network`), and it reconnects by itself if it has a saved profile.
- [ ] **Wi-Fi**: the inactive app-joined profile is gone, the active one on `wlan0` is kept (`detail` `kept: in use: <ssid>`, status `partial`), the hand-made profile and wired profiles are untouched; the app is still connected.
- [ ] **Forwarding**: on this (already used) Pi → `skipped`, "original values unknown; left as is", and `sysctl net.ipv4.ip_forward` unchanged. On a fresh Pi with `ip_forward=0`: enable a route, check `cat /var/lib/rpi-netmgr/routes/sysctl-original.json` → `{"ip_forward":0,"rp_filter":…}`; reset → `ok`, `sysctl net.ipv4.ip_forward` → `0`, the file is gone.
- [ ] **After done**: `POST /routes` works again; `GET /reset` keeps the report until the service restarts (`idle` after).
- [ ] **CLI**: `sudo systemctl stop rpi-netmgr; sudo systemd-run --wait --pipe --collect --unit=rpi-netmgr-uninstall-reset.service -p EnvironmentFile=-/etc/rpi-netmgr.env -p RuntimeMaxSec=180 /opt/rpi-netmgr/current/rpi-netmgr-server reset --all; echo $?` → JSON lines on stdout, exit `0` (or `1` if a category failed); `… reset` alone → usage, exit `2`. Start the service again.
- [ ] **Uninstall**: `deploy.sh <user>@<host> --uninstall` (no `--yes`) → prints the plan, exit `2`, nothing changed. With `--yes` → the step summary, exit `0`; `/opt/rpi-netmgr`, `/var/lib/rpi-netmgr`, `/etc/rpi-netmgr.env`, the unit, `/etc/sudoers.d/rpi-netmgr`, `/etc/rpi-netmgr-deploy.conf` and `/usr/local/sbin/rpi-netmgr-install` are gone; SSH over the active Wi-Fi still works.
- [ ] **Old helper**: on a Pi with the previous helper, `--uninstall --yes` → exit `3`; a normal deploy then prints the bootstrap command.
- [ ] **Old binary**: with only a release that has no reset mode, the reset step fails with "binary has no reset mode; nothing was reset", no server is started (`journalctl -u rpi-netmgr-uninstall-reset` is empty), and the uninstall goes on (exit `9`).
- [ ] **Did not run**: with another helper run holding the lock (or `sudo` refused), `--uninstall --yes` → exit `7`, nothing removed; retrying afterwards works.

## Deploy to a Pi

The binary is built on the dev machine (the "source") and copied to the Pi over SSH. The Pi never compiles anything. Agents can do the whole flow with the `deploy-pi` skill (`.opencode/skills/deploy-pi/SKILL.md`).

Requirements:
- **Dev machine:** Docker Desktop running (the build runs in a `linux/arm64` `rust:1.100.1-trixie` container, which is native on Apple Silicon), `ssh`, `scp`, `curl`.
- **Pi:** 64-bit OS (`uname -m` = `aarch64`) with systemd, reachable over SSH with **key login** (`ssh-copy-id <user>@<host>` once).

```sh
backend/deploy/deploy.sh <user>@<host>              # build, upload, install, health check
backend/deploy/deploy.sh <user>@<host> --rollback   # switch to the previous release
backend/deploy/deploy.sh <user>@<host> --uninstall --yes   # reset everything, then remove the backend
backend/deploy/build-arm64.sh                       # build only
```

`build-arm64.sh` writes `backend/target/linux-arm64/release/rpi-netmgr-server` (aarch64 ELF). It never touches `target/release`. Cargo caches live in the Docker volumes `rpi-netmgr-cargo-registry` and `rpi-netmgr-cargo-git`.

**One-time bootstrap.** `sudo` on the Pi needs a password, so the first deploy stops with exit code 3 and prints a command. Run it in your own terminal:
```sh
ssh -t <user>@<host> 'sudo bash ~/rpi-netmgr-staging/pi-bootstrap.sh'
```
It installs a root-owned install helper and a sudoers rule that allows the user to run **only** that helper without a password, with exactly the arguments `""` (none), `--rollback`, `--uninstall` and `--version`. Then it performs the first install. After that, `deploy.sh` runs unattended. If `pi-install.sh` changes (version or content), `deploy.sh` asks for the bootstrap again. Trade-off: the SSH user can then replace the root-run backend without a password.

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
| `/etc/sudoers.d/rpi-netmgr` | root 0440 | `<user> ALL=(root) NOPASSWD: /usr/local/sbin/rpi-netmgr-install "", … --rollback, … --uninstall, … --version` |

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

`--uninstall`: see [Uninstall](#uninstall).

### Uninstall

```sh
backend/deploy/deploy.sh <user>@<host> --uninstall          # prints what will be removed, exits 2
backend/deploy/deploy.sh <user>@<host> --uninstall --yes    # does it
```

It doesn't build or upload anything; it runs `sudo -n /usr/local/sbin/rpi-netmgr-install --uninstall` on the Pi. The helper logs each step, keeps going when one fails, and prints a summary at the end:
1. stops `rpi-netmgr`;
2. runs `rpi-netmgr-server reset --all` (see [Reset](#reset)) as the transient unit `rpi-netmgr-uninstall-reset.service` (`systemd-run --wait --pipe`, `EnvironmentFile=-/etc/rpi-netmgr.env`, so the env file is parsed exactly as systemd parses it for the service, and `RuntimeMaxSec=180`). Only a binary that has the reset mode is ever started (an older binary would ignore the arguments and start the full server): the current release's, else the newest release that has it; if none has it, the step fails with "binary has no reset mode; nothing was reset". It is skipped if the service could not be stopped. **Wi-Fi profiles in use are kept**, so a headless Pi stays reachable; a failure here is logged and the uninstall goes on;
3. stops leftover `rpi-netmgr-*` transient units (a warning if that fails), then disables the service, removes the unit and runs `daemon-reload`;
4. deletes `/opt/rpi-netmgr`, `/var/lib/rpi-netmgr` (the API token, VPN configs, …), `/etc/rpi-netmgr.env` (the BLE PIN), `/run/rpi-netmgr` and the staging dir;
5. last, removes `/etc/sudoers.d/rpi-netmgr`, `/etc/rpi-netmgr-deploy.conf` and the helper itself (a failure after this point needs a manual fix).

**Deploy first if the helper is old.** A helper older than the local one has no `--uninstall` (or its sudoers rule doesn't allow it): `deploy.sh` then exits `3`. `--uninstall` uploads nothing, so run a normal deploy first (`deploy.sh <user>@<host>`): it uploads the current helper and prints the one-time bootstrap command if needed. Run that (it also installs the current backend), then run the uninstall again.

**Results** (`deploy.sh --uninstall --yes`):
- `0`: everything removed; the helper printed the step summary.
- `9`: the helper ran every step, but some failed (see the `FAILED` lines of the summary). **Don't retry**: the helper and the sudoers rule are gone by then, so fix the rest by hand (`ssh -t <user>@<host> sudo …`). A failed reset leaves the app's network changes in place.
- `7`: the uninstall did not run (e.g. sudo refused, another helper run holds the lock, or an early helper error). Nothing (or almost nothing) was removed and the helper is still there, so it is **safe to retry** once the cause is fixed.
- `1`: the SSH connection was lost during the uninstall (e.g. the reset removed the Wi-Fi network it ran over). The helper keeps going on the Pi; check by hand once it is reachable again (`ls -d /opt/rpi-netmgr /var/lib/rpi-netmgr /usr/local/sbin/rpi-netmgr-install`).
- `3`: the helper is too old (or missing); deploy first, see above.

**BlueZ bonds are not removed** (the backend doesn't track which bonded device is which phone). To remove them by hand on the Pi:
```sh
bluetoothctl devices            # lists bonded/known devices: "Device AA:BB:CC:DD:EE:FF <name>"
bluetoothctl remove <MAC>       # for each phone you paired with the Pi
```
Also "forget" the Pi in the phone's Bluetooth settings.

### `deploy.sh` exit codes

| Code | Meaning |
|---|---|
| 0 | Deployed (or rolled back) and `GET /api/v1/health` returned `"name":"rpi-netmgr"`; or uninstalled |
| 1 | Unexpected error; during `--uninstall`: the SSH connection was lost (the helper keeps going on the Pi) |
| 2 | Usage error or invalid user/host, or `--uninstall` without `--yes` |
| 3 | One-time bootstrap needed: run the printed command (`--uninstall`: the helper is too old; deploy first) |
| 4 | Preflight failed: Docker not running, SSH key login failed, not aarch64 or not systemd |
| 5 | Build failed |
| 6 | Upload failed |
| 7 | Install or rollback failed on the Pi (the helper printed the journal and restored the previous release); `--uninstall`: the uninstall did not run, safe to retry |
| 8 | Health check failed after about 20 s (journal tail printed) |
| 9 | `--uninstall` finished with errors (the helper printed a per-step summary); don't retry, fix by hand |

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

The unit sets `StateDirectory=rpi-netmgr` and `StateDirectoryMode=0700`, so systemd creates `/var/lib/rpi-netmgr` (root, `0700`) before start; the API token file, the free-interfaces file (both `0600`) and the VPN configs (`vpn/`, `0700`) live there and survive updates and rollbacks. When running the binary by hand, create the directory yourself or point `API_TOKEN_FILE`, `FREE_IFACES_FILE` and `VPN_DIR` somewhere writable.

Hardening (see comments in the file): the service runs as root, because the BlueZ D-Bus policy needs it. It has **no capabilities** (`CapabilityBoundingSet=` and `AmbientCapabilities=` are empty), plus `PrivateDevices`, `MemoryDenyWriteExecute`, `ProtectSystem=full` and others. D-Bus and network access still work. Wi-Fi changes go through NetworkManager over D-Bus (NetworkManager does the privileged work, and its polkit policy allows root), so no extra capability is needed. OpenVPN tunnels are transient units started by systemd over D-Bus: they run outside this unit's sandbox (openvpn needs `CAP_NET_ADMIN` and `/dev/net/tun`), so the unit file needs no change for them.
