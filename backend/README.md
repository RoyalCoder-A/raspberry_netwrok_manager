# rpi-netmgr backend

Rust backend for the Raspberry Pi Network Manager. A single binary, `rpi-netmgr-server`, runs:

- **HTTP API** (axum) under `/api/v1`, listening on `BIND_ADDR`. Every route except `/health` needs a Bearer token (see [HTTP API](#http-api)).
- **BLE IP discovery and Wi-Fi provisioning** (Linux only, via BlueZ/`bluer`): a GATT service that lets the mobile app find the Pi's private IPv4 address, HTTP port and API token, and manage its Wi-Fi interfaces when the Pi has no network. Before the app can use it, it must unlock the service with a fixed PIN.
- **Wi-Fi management** through NetworkManager over the system D-Bus: status, scan and connect, per Wi-Fi interface (`wlan0`, a USB dongle `wlan1`, …), with automatic revert to the previous network when a switch fails. A Wi-Fi interface can also be **freed** (kept disconnected for later use, e.g. a hotspot) while the Pi stays connected over another interface (see [Freeing a Wi-Fi interface](#freeing-a-wi-fi-interface)).

The BLE part runs as a background task next to the HTTP server. If Bluetooth is unavailable (no adapter, `bluetoothd` down), the error is logged and BLE retries every 30 s. The HTTP API keeps running.

Workspace layout:
- `crates/core` (`rpi-netmgr-core`): domain logic (IP selection, PIN guard, Wi-Fi service and validation, API token). No HTTP, D-Bus or BlueZ dependencies.
- `crates/server` (`rpi-netmgr-server`): HTTP server, auth, config, the NetworkManager adapter (`net`) and the `ble` module (BlueZ parts Linux-only; the Wi-Fi command protocol in `ble/wifi_cmd.rs` is plain code that compiles everywhere).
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

Shapes:
- **Interface:** `{"name":"wlan0","kind":"wifi"|"ethernet","state":"connected"|"connecting"|"disconnected"|"unavailable","ssid":str|null,"signal":0-100|null,"ipv4":"192.168.1.20"|null,"operation":Operation|null,"free":bool}` (`free` is always `false` for Ethernet)
- **Network:** `{"ssid":"Home","signal":0-100,"secure":bool,"in_use":bool}`. Deduplicated by SSID (strongest kept), hidden networks dropped, sorted by signal (strongest first).
- **Operation** (latest connect on that interface): `{"state":"connecting"|"succeeded"|"failed","ssid":"Home","error":null|"wrong_password"|"not_found"|"timeout"|"failed","reverted":bool}`
- **Errors:** `{"error":"<message>"}` with the status codes above.

Input rules (the same over BLE): interface name `^[a-zA-Z0-9_-]{1,15}$` and must be a Wi-Fi interface; SSID 1–32 bytes of UTF-8 without control characters; password `null` for open networks, else 8–63 printable ASCII characters or exactly 64 hex characters.

**Connect is fire-and-forget.** The switch runs in the background (up to 30 s), so a phone connected through the interface being switched isn't left hanging. Poll `GET /network` until that interface's `operation.state` is no longer `connecting`. On failure the Pi deletes a profile it just created, re-activates the previous connection on that interface and reports `"reverted":true` (`false` if there was nothing to go back to). Each interface is independent: `wlan0` and `wlan1` can be switched separately.

Passwords are never returned, logged or included in `Debug` output.

### Freeing a Wi-Fi interface

**Free** takes a Wi-Fi interface out of normal use so a later feature (e.g. a hotspot) can use it: the backend disconnects it and turns off its NetworkManager autoconnect, so it stays disconnected. NetworkManager keeps managing it, and saved Wi-Fi profiles are kept. Ethernet interfaces can't be freed (404).

**Safety rule.** Freeing is only allowed while at least one **other** Wi-Fi or Ethernet interface (NetworkManager lists no virtual ones) is `connected` with a private RFC1918 IPv4 (`10/8`, `172.16/12`, `192.168/16`). Interfaces that are free themselves don't count as that remaining link. Otherwise the request is refused with `409 {"error":"conflict: no other connected interface"}` (BLE: `conflict`). The checks run in this order: valid name (400) → Wi-Fi interface (404) → no connect, free or unfree running on it (409 busy) → safety rule (409 conflict). Freeing an already free interface returns 200 again, as long as the rule holds.

**Use again** (`unfree`) removes the interface from the free set and turns autoconnect back on. NetworkManager then reconnects it to the best saved profile by itself (the response may still show `disconnected`; poll `GET /network`). Connecting a free interface to a network (`POST /wifi/{iface}/connect` or the BLE `connect`) also unfrees it first.

**Persistence.** The free set is stored in `FREE_IFACES_FILE` (default `/var/lib/rpi-netmgr/free-ifaces.json`) and survives restarts and reboots. NetworkManager's per-device autoconnect flag is runtime-only (a reboot or a NetworkManager restart resets it), so the server re-applies the set: once at startup before it starts listening (bounded to 15 s), then every **30 s** in the background. Each pass turns autoconnect off and disconnects every stored interface that is present; interfaces that are absent (e.g. an unplugged USB dongle) stay in the set and are handled when they reappear. Failures are logged at `warn` and never stop the server. Worst case, a freed interface reconnects for up to 30 s after NetworkManager restarts.

If the client reaches the Pi through the interface it frees, the response may never arrive. The app then re-reads Info over BLE to get the Pi's new IP.

**Accepted risk: plain HTTP on the LAN.** There is no TLS. The Bearer token and Wi-Fi passwords sent to `/connect` travel unencrypted over the local network, so anyone who can sniff that network can capture them. This is accepted for a home LAN. Use the BLE path (encrypted link) to send a password when the LAN isn't trusted.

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

The unit sets `StateDirectory=rpi-netmgr` and `StateDirectoryMode=0700`, so systemd creates `/var/lib/rpi-netmgr` (root, `0700`) before start; the API token file and the free-interfaces file (both `0600`) live there and survive updates and rollbacks. When running the binary by hand, create the directory yourself or point `API_TOKEN_FILE` and `FREE_IFACES_FILE` somewhere writable.

Hardening (see comments in the file): the service runs as root, because the BlueZ D-Bus policy needs it. It has **no capabilities** (`CapabilityBoundingSet=` and `AmbientCapabilities=` are empty), plus `PrivateDevices`, `MemoryDenyWriteExecute`, `ProtectSystem=full` and others. D-Bus and network access still work. Wi-Fi changes go through NetworkManager over D-Bus (NetworkManager does the privileged work, and its polkit policy allows root), so no extra capability is needed.
