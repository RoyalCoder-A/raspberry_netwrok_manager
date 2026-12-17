# Wi-Fi hotspot on a free interface
**Request:** Ability to turn on/off hotspot on raspberry. If the WIFI is free. Also manage clients, ssid and password as well
**Status:** APPROVED

## Goal
A **free** Wi-Fi interface (see `2026-12-17-free-wifi-interface`) can run a hotspot (access point). From the dashboard the user sets the SSID, password, band and hidden flag, turns the hotspot on or off, sees the connected clients and blocks or unblocks them. Hotspot clients get their own subnet and can reach the Pi, but **nothing is forwarded** (no internet, no LAN). A later routing feature will decide where their traffic goes.

## Decisions / answered questions
- Q: Internet for clients? → A: **Local only.** Each hotspot gets its own subnet. Clients reach only the Pi (DHCP and DNS from NetworkManager's dnsmasq). Forwarding to and from the hotspot is dropped. Routing (internet, VPN, …) is a future feature.
- Q: Client management? → A: **List + block/unblock.** List shows MAC, IP, hostname, connected and blocked. Blocking drops all IP traffic from that MAC (DHCP included) through nftables. The device may stay associated: NetworkManager's AP mode has no real "kick".
- Q: After a reboot? → A: **Restored.** The on/off state is persisted and re-applied at startup and by the 30 s reconciler.
- Q: Settings? → A: SSID, password (WPA2-PSK, always required), **band** (2.4 GHz default, or 5 GHz), **hidden SSID**. No open networks.
- Q: Transport? → A: **HTTP only** (a free interface implies another uplink, so HTTP is reachable).
- Lead decisions (tell me if you disagree):
  - The hotspot only runs on a **free** interface, and the interface **stays free** while the hotspot is on. While the hotspot is enabled, **Use again**, **Change network**/connect and **Free** on that interface return `409 conflict: hotspot is on`. The app disables those buttons with the hint "Turn off the hotspot first".
  - The config is kept when the hotspot is turned off or the interface is used again. **Delete** removes it.
  - `GET` returns the hotspot **password** to the authenticated owner, so it can be shown and shared like on a router admin page. It is never logged.
  - Subnet: `10.42.<k>.0/24`, gateway `10.42.<k>.1`, where `k` is the lowest of 1–254 not used by another config. It is assigned when the config is created and stored. It isn't editable in this feature.
  - **nftables is required** (`/usr/sbin/nft`, package `nftables`). Without it, turning the hotspot on returns 503, because NetworkManager's shared mode would otherwise NAT clients to the internet. The app shows a notice, like the OpenVPN one.

## Approach
**NetworkManager AP profile.** One profile per interface, id `rpi-netmgr-hotspot-<iface>`, created or updated over D-Bus. Settings:
- `connection`: type `802-11-wireless`, `interface-name=<iface>`, `autoconnect=false`.
- `802-11-wireless`: `mode=ap`, `ssid`, `band=bg|a`, `hidden`.
- `802-11-wireless-security`: `key-mgmt=wpa-psk`, `psk`, `proto=[rsn]`, `pairwise=[ccmp]`, `group=[ccmp]`, `pmf=1` (disabled; needed for brcmfmac on the Pi).
- `ipv4`: `method=shared`, `address-data=[10.42.k.1/24]`.
- `ipv6`: `method=disabled`.

NetworkManager runs dnsmasq (DHCP and DNS) itself. Activation goes through `ActivateConnection` on the device, which works even though the free interface has device autoconnect off.

**Firewall: a security boundary.** Core renders a complete ruleset for its own table, writes it atomically to `HOTSPOT_DIR/firewall.nft` (0600), and the server loads it with `nft -f <file>`. The load runs in a **systemd transient oneshot unit** (`rpi-netmgr-hotspot-fw.service`, over D-Bus, waiting for the job result), so the sandboxed server still spawns no processes and needs no capabilities. Ruleset shape:
```
table inet rpi_netmgr_hotspot
delete table inet rpi_netmgr_hotspot
table inet rpi_netmgr_hotspot {
  chain prerouting { type filter hook prerouting priority -150; policy accept;
    iifname "wlan0" ether saddr { aa:bb:cc:dd:ee:ff } drop }
  chain forward { type filter hook forward priority -150; policy accept;
    iifname { "wlan0" } drop
    oifname { "wlan0" } drop }
}
```
With no hotspot enabled, only the first two lines remain (the table is removed). Only validated interface names and MACs re-rendered from parsed bytes go into the file; no user string is copied verbatim. A drop verdict is final in nftables, so NetworkManager's own NAT rules can't forward hotspot traffic.

**Ordering:**
- Enable: firewall first, then activation.
- Disable: deactivate first, then firewall.
- While at least one hotspot is enabled, each reconcile pass re-applies the firewall. A reboot or an `nftables.service` flush would otherwise silently remove the isolation.

**Clients:**
- **Connected:** wpa_supplicant D-Bus (`fi.w1.wpa_supplicant1`, `GetInterface(iface)` → `Stations` → `Station.Address`), best effort. If that is unsupported or fails, ARP entries from `/proc/net/arp` on that interface (flag 0x2) are used instead.
- **Leases:** `/var/lib/NetworkManager/dnsmasq-<iface>.leases`, read by the server and parsed in core. Format: `expiry mac ip hostname clientid`. Hostname `*` means none.
- **Merge:** one row per MAC = connected ∪ leased ∪ blocked. Fields: `mac`, `ip`, `hostname`, `connected`, `blocked`.

**Persistence.** `HOTSPOT_DIR` (default `/var/lib/rpi-netmgr/hotspot`, 0700) holds `config.json` (0600, atomic writes via `fsutil`). It stores, per interface: `ssid`, `password`, `band`, `hidden`, `enabled`, `subnet` index `k`, and `blocked` MACs (max 64). A missing file means empty. A corrupt file is logged and treated as empty, like `FreeStore`.

**Core (`rpi_netmgr_core::hotspot`)**
- Types and validation:
  - SSID: reuse `validate_ssid`.
  - Password: reuse `Password` / `validate_password`. `Debug` is redacted everywhere.
  - `Band { Ghz2_4, Ghz5 }`, JSON `"2.4"`/`"5"`.
  - `MacAddr`: parse `aa:bb:cc:dd:ee:ff` or `aa-bb-…`, either case; display lowercase with colons.
- `HotspotBackend` trait (boxed `Send` futures like `WifiBackend`):
  - `apply_profile(iface, &HotspotProfile)`;
  - `activate(iface)` (starts activation, doesn't wait for completion);
  - `deactivate(iface)` (only if our profile is active on it; idempotent);
  - `delete_profile(iface)` (idempotent);
  - `link_state(iface) -> Off | Starting | On`;
  - `stations(iface) -> Vec<MacAddr>`;
  - `leases(iface) -> Vec<Lease>` (via core's `parse_leases`);
  - `apply_firewall(path)`;
  - `firewall_available() -> bool`.
- `HotspotService` holds the backend, the store and `Arc<WifiService>`. Per interface it shares `WifiService`'s exclusive hold, so a hotspot step, a connect and a free/unfree exclude each other (409 busy). Operations: `list`, `get`, `configure`, `enable`, `disable`, `delete`, `clients`, `block`, `unblock`, `reconcile`.
- `WifiService` learns which interfaces have the hotspot enabled:
  - `free`/`unfree`/`start_connect` return `Conflict("hotspot is on")`;
  - `reconcile_free` skips them (no disconnect).
- `render_firewall(enabled_ifaces, blocked)` and `parse_leases` are pure functions.

**HTTP API** (bearer, `/api/v1`). The UI is built against this contract.
- `Hotspot` JSON:
  ```
  {"interface":"wlan0","ssid":"PiNet","password":"…","band":"2.4"|"5","hidden":bool,
   "enabled":bool,"state":"off"|"starting"|"on"|"failed","error":str|null,
   "gateway":"10.42.1.1","subnet":"10.42.1.0/24","clients_connected":n}
  ```
  `state` is `failed` when the hotspot is enabled but not active or activating. `error` holds the last activation error, if any.
- `Client` JSON: `{"mac":"aa:…","ip":str|null,"hostname":str|null,"connected":bool,"blocked":bool}`

| Method & path | Success | Errors |
|---|---|---|
| `GET /hotspot` | `200 {"firewall_available":bool,"hotspots":[Hotspot]}` (configured interfaces only) | 401, 503 |
| `PUT /hotspot/{iface}` body `{"ssid","password","band","hidden"}` | `200 {"hotspot":Hotspot}`. Creates or replaces the config. If enabled, the profile is re-applied and re-activated. | 400 invalid field, 401, 404 not Wi-Fi, 409 busy, 503 |
| `POST /hotspot/{iface}/enable` | `202 {"hotspot":Hotspot}` (usually `starting`) | 401, 404 not Wi-Fi or not configured, 409 busy / `conflict: interface is not free`, 503 no nft / NetworkManager down |
| `POST /hotspot/{iface}/disable` | `200 {"hotspot":Hotspot}`, idempotent | 401, 404, 409 busy, 503 |
| `DELETE /hotspot/{iface}` | `204`: disables, then deletes the profile and config | 401, 404, 409, 503 |
| `GET /hotspot/{iface}/clients` | `200 {"clients":[Client]}` | 401, 404, 503 |
| `POST /hotspot/{iface}/clients/{mac}/block` and `/unblock` | `200 {"clients":[Client]}`. Firewall re-applied if enabled. | 400 bad MAC, 401, 404, 409 more than 64 blocked / busy, 503 |

Errors use the existing `{"error": …}` mapping. Malformed bodies use `bad_body` (serde's message is never echoed, because it could contain the password).

**App**
- Free Wi-Fi cards get a **Hotspot panel**:
  - an on/off switch (disabled when not configured, nft is missing or a step is running);
  - a state badge;
  - SSID, gateway/subnet and client count;
  - **Settings** and **Clients** buttons.
- Free cards without a config show **Set up hotspot**.
- With the hotspot on, Use again, Change network and Free are disabled, with a hint.
- **Settings page:** SSID, password (show/hide plus a "Generate" button for 16 random characters), band segmented control, hidden switch, Save, Delete.
- **Clients page:** a row per client (hostname or MAC, IP, a connected dot) with Block/Unblock. Pull-to-refresh, plus an auto refresh every 5 s while open.
- **Polling:** every 2 s while any hotspot is `starting` (like the VPN section).
- **Notice:** "Install nftables on the Pi to use the hotspot" when `firewall_available` is false.

## Work packages
### WP1 — Core hotspot domain
- Owns files: `backend/crates/core/src/hotspot/mod.rs` (new), `backend/crates/core/src/hotspot/store.rs` (new), `backend/crates/core/src/hotspot/firewall.rs` (new), `backend/crates/core/src/hotspot/leases.rs` (new), `backend/crates/core/src/wifi.rs`, `backend/crates/core/src/lib.rs`, `backend/crates/core/Cargo.toml` (only if needed)
- Depends on: none
- Tasks: types and validation, `HotspotBackend` trait, `HotspotStore`, `HotspotService` (incl. reconcile), `render_firewall`, `parse_leases`, `WifiService` hotspot hooks, export from `lib.rs`.
- Acceptance criteria:
  - [ ] AC1.1 SSID, password (8–63 printable or 64 hex), band and MAC are validated. Error messages never contain the password. `Debug` of config and request types redacts the password.
  - [ ] AC1.2 The store persists per-interface config, `enabled`, subnet index (lowest unused 1–254, stable once assigned) and up to 64 blocked MACs. Writes are atomic with 0600 via `fsutil`. A missing file means empty. A corrupt file means empty plus a `LoadWarning`. Memory only changes after a successful write.
  - [ ] AC1.3 `enable` checks, in order: valid name → Wi-Fi interface (404) → configured (404) → not busy (409) → interface is free (`Conflict("interface is not free")`) → `firewall_available` (`Unavailable`). Then it persists `enabled=true`, writes and applies the firewall, applies the profile and activates.
  - [ ] AC1.4 `disable` deactivates, persists `enabled=false`, then re-applies the firewall. `delete` disables, then deletes the profile and the config. `configure` on an enabled hotspot re-applies the profile and re-activates it.
  - [ ] AC1.5 `render_firewall` produces exactly the shape in Approach. It only contains validated interface names and canonical MACs. With no enabled hotspot it outputs only the create+delete lines.
  - [ ] AC1.6 `parse_leases` ignores malformed lines, maps hostname `*` to none, and never panics. `clients` merges stations, leases and blocked MACs into one row per MAC, sorted (connected first, then MAC).
  - [ ] AC1.7 With the hotspot enabled on an interface, `WifiService::free`, `unfree` and `start_connect` return `Conflict("hotspot is on")`, and `reconcile_free` neither disconnects it nor turns its autoconnect off.
  - [ ] AC1.8 `reconcile`: if any hotspot is enabled, re-applies the firewall. Then, for each enabled hotspot whose interface is present, Wi-Fi, free, not busy and in link state `Off`, re-applies the profile and activates. It records the last activation error per interface. It never touches interfaces that are absent or not free (logged by the caller through the returned error).
  - [ ] AC1.9 The hotspot uses the same per-interface exclusion as `WifiService` (connect / free / unfree / hotspot step → 409 busy instead of waiting). No mutex is held across `.await`.

### WP2 — Server: NetworkManager AP, firewall runner, HTTP, wiring, docs
- Owns files: `backend/crates/server/src/net/mod.rs`, `backend/crates/server/src/net/nm.rs`, `backend/crates/server/src/net/systemd.rs`, `backend/crates/server/src/net/hotspot.rs` (new, optional split), `backend/crates/server/src/routes.rs`, `backend/crates/server/src/state.rs`, `backend/crates/server/src/config.rs`, `backend/crates/server/src/main.rs`, `backend/crates/server/src/error.rs` (only if needed), `backend/crates/server/Cargo.toml` (only if needed), `backend/README.md`, `backend/deploy/rpi-netmgr.service` (comments only)
- Depends on: WP1
- Tasks: implement `HotspotBackend` on Linux (NetworkManager profile and activation, wpa_supplicant stations with ARP fallback, lease file read, firewall through a transient oneshot unit, `firewall_available` = `/usr/sbin/nft` exists). Add an unavailable stub on other platforms, the routes from the table, `HOTSPOT_DIR` config, the store load at startup, and hotspot reconcile at startup (inside the existing 15 s bound) and in the 30 s loop after `reconcile_free`. Update the README (concept, API, config, prerequisites, a manual hardware checklist).
- Acceptance criteria:
  - [ ] AC2.1 The NetworkManager profile has exactly the settings listed in Approach. It is found by id or interface binding and updated in place (no duplicates). The PSK is never logged or put in an error.
  - [ ] AC2.2 The firewall is loaded through systemd `StartTransientUnit` (oneshot, `ExecStart=/usr/sbin/nft -f <path>`), waiting for the job result. A failed job is an error. The server spawns no processes.
  - [ ] AC2.3 Lease reads only open `/var/lib/NetworkManager/dnsmasq-<validated iface>.leases` and are bounded in size (≤ 64 KiB read). A missing file means no leases. Station listing falls back to ARP when wpa_supplicant D-Bus fails.
  - [ ] AC2.4 All routes in the table exist behind the bearer token with the listed status codes. Bodies never echo serde errors. The `{mac}` path is validated (400). Responses carry the password only in the `Hotspot.password` field.
  - [ ] AC2.5 Non-Linux builds compile and run (hotspot calls return 503, `firewall_available=false`).
  - [ ] AC2.6 `cargo fmt --check && cargo clippy --all-targets -- -D warnings` passes, and `deploy/build-arm64.sh` builds.

### WP3 — App: hotspot UI
- Owns files: `frontend/lib/models/hotspot.dart` (new), `frontend/lib/api/pi_api_client.dart`, `frontend/lib/features/hotspot/hotspot_controller.dart` (new), `frontend/lib/features/hotspot/hotspot_panel.dart` (new), `frontend/lib/features/hotspot/hotspot_edit_page.dart` (new), `frontend/lib/features/hotspot/hotspot_clients_page.dart` (new), `frontend/lib/features/dashboard/interface_card.dart`, `frontend/lib/features/dashboard/dashboard_page.dart`, `frontend/lib/features/dashboard/dashboard_controller.dart`
- Depends on: none (builds against the HTTP contract above; runs in parallel with WP1)
- Tasks: models, client methods for every route, controller (loads `GET /hotspot` with the dashboard, polls while `starting`), panel on free cards, settings page, clients page, disabling the conflicting buttons on cards with the hotspot on, the nftables notice. Use the Keel design system and follow the VPN feature's patterns.
- Acceptance criteria:
  - [ ] AC3.1 Every route in the API table has a client method with the documented status handling. Error text comes from the `{"error"}` body.
  - [ ] AC3.2 Only free Wi-Fi cards show the hotspot panel. The switch enables and disables. A non-free card never offers the hotspot.
  - [ ] AC3.3 With the hotspot on, Use again, Change network and Free are disabled, and the card shows "Turn off the hotspot first".
  - [ ] AC3.4 The settings page validates SSID (1–32 bytes) and password (8–63 chars) before saving. It has band and hidden controls, a show/hide and Generate password, and Delete with a confirmation.
  - [ ] AC3.5 The clients page lists clients with Block/Unblock, refreshes every 5 s while open and stops the timer on dispose.
  - [ ] AC3.6 The state polls every 2 s while any hotspot is `starting`, and stops otherwise or on dispose. `firewall_available=false` shows the nftables notice and disables the switch.
  - [ ] AC3.7 `flutter analyze` is clean.

## Out of scope
- Routing or forwarding hotspot traffic (internet, VPN, policy routing): a future feature.
- BLE control of the hotspot.
- Open (passwordless) hotspots, custom channel, max clients, editable subnet, MAC allow-lists.
- A real deauth "kick" of clients.
- Hotspot on Ethernet or on a non-free interface.

## Risks / notes
- **Not verifiable without hardware:** whether NetworkManager accepts the AP profile on the Pi's brcmfmac chip or a dongle (5 GHz AP needs a regulatory country set and driver support; a failure shows as `failed` with the error), whether wpa_supplicant exposes `Stations`, and whether the transient `nft` unit works under polkit as root. The README checklist covers these.
- NetworkManager's shared mode sets `net.ipv4.ip_forward=1` globally while a hotspot is active. Our forward-drop only covers hotspot interfaces; other forwarding behavior on the Pi is unchanged by this feature.
- If the uplink LAN itself uses `10.42.k.0/24`, the hotspot subnet collides. This is rare and documented; an editable subnet is out of scope.
- The firewall is re-applied every 30 s while a hotspot is on, as one short systemd oneshot (deliberate: isolation must survive an nftables flush).
- No automated tests (project rule).
