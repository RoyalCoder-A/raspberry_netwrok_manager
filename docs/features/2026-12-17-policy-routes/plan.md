# Policy routes (source → destination via VPN / interface / block)
**Request:** Ability to define routes: We should be able to define routes, like this source ips, going to these ips, should go through this vpn/network. We need some alias options as well, like ip range for hotspot and local network. So forexample we say local network going to internet should go through this vpn. Same for hotspot
**Status:** APPROVED

## Goal
The user defines an ordered list of routes on a Pi. Each route says: traffic from these **sources** to these **destinations** goes **via** a VPN tunnel or an uplink interface, or is blocked. Sources and destinations can be aliases that are resolved live (hotspot subnets, an interface's local network, this Pi, the internet) or custom IPv4 addresses/CIDRs. Hotspot clients matched by a route can leave their isolation, and their DNS follows the route.

## Decisions / answered questions
- Q: What does "local network" mean? → A: There are **two separate aliases**:
  - **Local network (iface)** means devices on that interface's subnet that use the Pi as their gateway (forwarded traffic).
  - **This Pi** means traffic the Pi itself creates.
- Q: Which source aliases? → A: This Pi, Hotspot (per interface), All hotspots, Local network (per interface), and custom IPs/CIDRs.
- Q: Which targets ("via")? → A: A VPN tunnel, an uplink interface (through its gateway), or Block (drop).
- Q: What happens when the target is down? → A: **Per-route `kill_switch`** switch, on by default.
  - On: matching traffic is dropped until the target is back.
  - Off: traffic falls back to the Pi's normal routing. Hotspot clients still get forwarded in that case, because the route allows it.
- Q: Overlapping routes? → A: **Ordered list, first match wins**. The app reorders routes by drag and drop.
- Q: DNS? → A: **In scope.**
  - For hotspot sources, DNS queries to the Pi (`10.42.k.1:53`) are DNAT-ed to the route's DNS server and then routed like any other packet of the route.
  - For **This Pi**, the Pi's own outgoing DNS (port 53, not to 127/8) is DNAT-ed the same way.
  - This only applies to routes that have the **Internet** destination and a `dns` server set. The app pre-fills `1.1.1.1`.
  - LAN devices' DNS can't be intercepted, because their queries don't pass through the Pi. This is documented.
- Lead decisions (change in review if needed):
  - IPv4 only. IPv6 is not routed or blocked by routes; this is documented as a possible leak for LAN and This Pi sources. Hotspots already have IPv6 disabled.
  - Max **32** routes. Each route has 1–8 sources and 1–8 destinations, with no duplicates.
  - A route whose VPN or hotspot was deleted stays stored. Its status becomes `error` ("VPN 3 not found"), and with the kill switch on its traffic stays blocked. Deleting a VPN or hotspot is **not** refused.
  - The **Internet** destination means "any IPv4 address except the Pi's own connected subnets (all interfaces, hotspots included) and 127/8". This way a "This Pi → Internet via VPN" route doesn't cut the Pi off from its LAN or its hotspots.
  - Routes are managed over HTTP only (no BLE), like VPN.
  - Routes leave the rest of the network alone: the Pi's own replies to incoming connections (`ct direction reply`), packets addressed to the Pi itself (`fib daddr type local`), and OpenVPN's own tunnel packets (socket mark) are never matched.

## Approach

### How it works on the Pi
All matching is done in nftables, and the routing itself through fwmark-based policy routing:
- **Mark:** the route with id `N` (1–32) uses fwmark `0x5200 | N` (mask `0xff00` means "ours") and routing table `1000 + N`.
- **ip rules:** each enabled VPN or interface route gets one rule, `priority 10000+position fwmark 0x52NN/0xffff lookup 10NN`.
- **Table `10NN` contents:**
  - VPN target that is up: `default dev rvpn<id>`.
  - Interface target that is up: `default via <gw> dev <iface>`, plus `<iface subnet> dev <iface> scope link`. If the interface has no gateway, only `default dev <iface>`.
  - When `kill_switch` is on: also `unreachable default metric 4294967295`, so the lookup never falls through to the main table.
  - When the target is down and the kill switch is off, the table stays empty and the lookup falls through to `main`.
- **nftables table `ip rpi_netmgr_routes`** (fully replaced on each load, like the hotspot table):
  - `chain rt_dns_pre` (nat prerouting, priority -100): for each hotspot source of a route with Internet + `dns`, in route order:
    `iifname "<hs>" ip saddr <subnet> ip daddr <gw> meta l4proto {udp,tcp} th dport 53 dnat to <dns>`.
  - `chain rt_dns_out` (nat output, priority -100): for This Pi routes with Internet + `dns`:
    `meta mark & 0xff00 != 0x5300 ip daddr != 127.0.0.0/8 meta l4proto {udp,tcp} th dport 53 dnat to <dns>` (first route only).
  - `chain rt_mark_pre` (filter prerouting, priority -90, which is after DNAT) and `chain rt_mark_out` (type route output, priority -90):
    - These first skip packets that must never be matched: `ct direction reply return`, `fib daddr type local return`, and in `rt_mark_out` also `meta mark 0x5300 return` (OpenVPN's own packets).
    - Then each enabled route in order, as `<src match> <dst match> <verdict>`:
      - The verdict is `meta mark set 0x52NN ct mark set 0x5252 return`, or `drop` for Block routes.
      - `rt_mark_pre` gets the forwarded sources; `rt_mark_out` gets the This Pi sources.
      - Source matches:
        - `iifname "<hs>" ip saddr 10.42.k.0/24` for a hotspot.
        - `iifname "<iface>" ip saddr <subnet>` for a local network.
        - `ip saddr <cidr>` for a custom CIDR.
        - no source match for This Pi (`rt_mark_out` only).
      - Destination matches:
        - `ip daddr != { <connected subnets>, 127.0.0.0/8 }` for Internet.
        - `ip daddr <subnet>` for a local network or hotspot destination.
        - `ip daddr <cidr>` for a custom CIDR.
      - Sources or destinations that can't be resolved right now are left out. If nothing is left, the route renders no rule, and its status is `waiting` or `error`.
  - `chain rt_forward` (filter forward, priority -160): `meta mark & 0xff00 == 0x5200 ct mark set 0x5252 accept`.
  - `chain rt_postnat` (nat postrouting, priority 100): `meta mark & 0xff00 == 0x5200 oifname != "lo" masquerade`.
  - `chain rt_guard` (filter postrouting, priority 0): for each kill-switch route, `meta mark 0x52NN oifname != "<target dev>" drop`. This is the real kill switch; it doesn't depend on route timing.
- **Hotspot firewall change:** the forward drops become `iifname {…} ct mark != 0x5252 drop` and `oifname {…} ct mark != 0x5252 drop`. Hotspot isolation stays the default, and only flows a route allowed get through (replies included, via the conntrack mark).
- **OpenVPN tail change:** the server-owned tail gets `mark 0x5300` (constant `VPN_SOCKET_MARK`). At startup, `openvpn.conf` is regenerated for every stored config, so existing configs get the new tail too. Running tunnels pick it up at their next restart; this is documented.
- **sysctl:** while at least one route is enabled, `net.ipv4.ip_forward=1` and `net.ipv4.conf.all.rp_filter=2` (loose) are set. They are never turned off, because NetworkManager's shared mode also needs forwarding.
- **Applying** (the server spawns no process, as before): systemd transient oneshot units over D-Bus, reusing `run_oneshot`:
  - `rpi-netmgr-routes-ip.service`: `/usr/sbin/ip -force -batch <ROUTES_DIR/routes.ip>`. The batch first deletes everything we own (`rule del priority P` for P in 10000..=10031 and `route flush table T` for T in 1001..=1032), then adds the current state. `-force` ignores "not found" errors on the deletes.
  - `rpi-netmgr-routes-fw.service`: `/usr/sbin/nft -f <ROUTES_DIR/routes.nft>`.
  - `rpi-netmgr-routes-sysctl.service`: `/usr/sbin/sysctl -w net.ipv4.ip_forward=1 net.ipv4.conf.all.rp_filter=2`.

  Order of a load: sysctl (if needed), then nft, then ip. All user values are rendered from parsed types (`Ipv4Net`, validated interface names, ids); no user string is copied verbatim.

### Live resolution and reconcile
`RouteService::reconcile` reads a **snapshot** and renders from it:
- the IPv4 address and netmask of each interface (via `if-addrs`, giving the connected subnets);
- the default gateway of each interface (the backend parses `/proc/net/route`; the pure parser lives in core);
- the enabled hotspots (`HotspotService::enabled_subnets()`, new);
- the VPN ids and names (`VpnService::config_names()`, new; a VPN counts as up when `rvpn<id>` has an IPv4).

It writes the two files and loads them **only when the rendered text changed**, or at least every 30 s, which repairs an external flush. It runs at startup (after the hotspot and VPN reconcile) and every **5 s** in its own loop, so a tunnel that comes up is used within about 5 s. A per-route status is kept in memory:
- `active`: rules are rendered and the target is up;
- `disabled`;
- `waiting`: the target is down, or no source/destination is resolvable;
- `error`: the VPN or hotspot is missing, or the load failed.

Each status comes with a short `detail`. A failed load records its error for all enabled routes and is retried on the next tick. Changes made through the API (create, update, delete, enable, disable, reorder) trigger an immediate reconcile. Loads are serialized by an async mutex.

### Data model and storage (core)
`ROUTES_DIR` (default `/var/lib/rpi-netmgr/routes`, mode 0700) contains `routes.json` (0600, atomic writes, order = list order), `routes.ip` and `routes.nft`. A corrupt file is logged and treated as empty, like the other stores.

```jsonc
Route = {
  "id": 1,                       // 1–32, lowest free
  "name": "Hotspot via Home",    // 1–64 chars, no control chars, unique (case-insensitive)
  "enabled": true,
  "sources": [Source],           // 1–8, no duplicates
  "destinations": [Destination], // 1–8, no duplicates
  "via": Via,
  "kill_switch": true,           // ignored for block
  "dns": "1.1.1.1" | null,       // only used with the internet destination; null = no DNS redirect
  "status": "active|disabled|waiting|error",  // response only
  "detail": "VPN 3 is not connected" | null    // response only
}
Source      = {"type":"this_pi"} | {"type":"all_hotspots"} | {"type":"hotspot","iface":"wlan1"}
            | {"type":"local_network","iface":"wlan0"} | {"type":"cidr","cidr":"192.168.1.0/24"}
Destination = {"type":"internet"} | {"type":"hotspot","iface":"wlan1"}
            | {"type":"local_network","iface":"eth0"} | {"type":"cidr","cidr":"8.8.8.8/32"}
Via         = {"type":"vpn","id":3} | {"type":"interface","iface":"wlan0"} | {"type":"block"}
```
Validation (400 `InvalidInput`):
- Interface names go through `validate_iface_name`. Interface targets may not start with `rvpn`.
- A CIDR is `a.b.c.d` or `a.b.c.d/0–32`. It is normalized to its network address, and `/0` is rejected ("use Internet").
- A VPN id must be 1–16. Whether it exists is checked at reconcile time, not on save.
- `dns` must be a unicast IPv4 address that is not 0.0.0.0, broadcast or 127/8.
- `this_pi` can't be mixed with other sources in the same route, because the rule lives in a different chain. Make a second route for that.

Errors: a 33rd route or a duplicate name gives 409 `Conflict`.

### API (bearer-protected, `routes.rs`)
| Method / path | Body | Response |
|---|---|---|
| `GET /api/v1/routes` | – | 200 `{"available":bool,"routes":[Route]}`. `available` means `ip`, `nft` and `sysctl` are installed |
| `POST /api/v1/routes` | Route without `id`/`status`/`detail`; `enabled` defaults to true, `kill_switch` to true, `dns` to null | 201 `{"route":Route}` (appended at the end) |
| `PUT /api/v1/routes/{id}` | same as POST (full replace, keeps the position) | 200 `{"route":Route}` |
| `DELETE /api/v1/routes/{id}` | – | 204 |
| `POST /api/v1/routes/{id}/enable` · `/disable` | – | 200 `{"route":Route}` |
| `PUT /api/v1/routes/order` | `{"ids":[3,1,2]}` (must be a permutation of all ids) | 200 `{"routes":[Route]}` |

The responses of create, update, enable, disable and reorder come after the immediate reconcile. If that reconcile fails, the change is still saved, the status is `error`, and the response is still 2xx. Bad JSON gives the generic `bad_body` message.

### App
- `models/route.dart`: the `Route`, `RouteSource`, `RouteDestination` and `RouteVia` sealed classes and the `RouteStatus` enum (unknown values map to `waiting`). `fromJson` throws `FormatException` on bad data. Each model has a `label` helper ("Hotspot wlan1", "Local network wlan0", "Internet", "This Pi", "VPN Home").
- `PiApiClient`: `listRoutes`, `createRoute`, `updateRoute`, `deleteRoute`, `setRouteEnabled`, `reorderRoutes`.
- **Dashboard → "Routes" section** (below VPN), `features/routes/routes_section.dart`:
  - A reorderable list. Each row shows the name, a one-line summary (`Hotspot wlan1 → Internet via VPN Home`), a status badge with the detail, and an enable switch.
  - An "Add route" button.
  - Notices when the tools are not available, and in BLE-only mode.
  - Polls every 5 s while any enabled route is `waiting` (stops after 60 s or on dispose).
- `features/routes/route_edit_page.dart` (add and edit):
  - Name.
  - **Sources:** chips/checkboxes for This Pi, All hotspots, one per configured hotspot, one per interface (Local network), and custom CIDR entries (add/remove, checked on the client too).
  - **Destinations:** Internet, Local network / Hotspot per interface, and custom CIDRs.
  - **Via:** a dropdown with the VPN configs (by name), the uplink interfaces (Wi-Fi/Ethernet that are not hotspots), and Block.
  - A kill-switch switch (hidden for Block).
  - A DNS server field, shown when Internet is a destination and a hotspot or This Pi source is chosen. It is pre-filled with `1.1.1.1` and can be cleared.
  - A warning when This Pi + Block, or This Pi + kill switch, is chosen ("the Pi may lose internet access").
  - Delete, with a confirm dialog.
- The data for the pickers comes from the dashboard's interfaces, the VPN list and the hotspot list, which are already loaded. The page uses the Keel design system widgets.

## Work packages

### WP1 — Core: routing domain + hotspot/VPN hooks
- Owns files: `backend/crates/core/src/routing/mod.rs` (new), `routing/model.rs` (new: types, validation, `Ipv4Net`), `routing/store.rs` (new), `routing/render.rs` (new: ip batch + nft, pure), `routing/snapshot.rs` (new: if-addrs and the `/proc/net/route` parser), `backend/crates/core/src/lib.rs`, `backend/crates/core/src/hotspot/firewall.rs`, `backend/crates/core/src/hotspot/mod.rs` (only `enabled_subnets()`), `backend/crates/core/src/vpn/sanitize.rs` (tail `mark`), `backend/crates/core/src/vpn/mod.rs` and `vpn/store.rs` (only `config_names()` and regenerating `openvpn.conf` at startup), `backend/crates/core/Cargo.toml`
- Depends on: none
- Tasks:
  - Everything under "How it works", "Live resolution" and "Data model".
  - Public API:
    - `RoutingBackend` port (`BoxFuture`): `apply_ip(path)`, `apply_nft(path)`, `enable_forwarding()`, `tools_available() -> bool`, `default_gateways() -> HashMap<String, Ipv4Addr>`.
    - `RouteService::new(backend, store, Arc<HotspotService>, Arc<VpnService>)`, with `list`, `create`, `update`, `delete`, `set_enabled`, `reorder`, `reconcile(force: bool)`.
    - `RouteStore::load(dir) -> (Self, Option<LoadWarning>)`.
    - Request/response types with serde as in the contract.
    - Constants: marks, tables, priorities, unit names, binary paths.
- Acceptance criteria:
  - [ ] AC1.1 Validation follows the "Data model" rules exactly (limits, CIDR normalization, `/0` rejected, `this_pi` not mixed with other sources, `dns` rules, unique names, 32 max, lowest free id).
  - [ ] AC1.2 The rendered nft ruleset has the chains, priorities and order described: skip rules first, routes in list order, first match wins via `return`, Block routes as `drop`, the kill-switch guard, masquerade and forward accept. The Internet destination excludes all connected subnets and 127/8. Unresolvable parts are left out.
  - [ ] AC1.3 The rendered ip batch deletes all owned priorities and tables first, then adds one fwmark rule per active VPN/interface route and the table contents described, including `unreachable` when the kill switch is on.
  - [ ] AC1.4 DNS DNAT is rendered only for routes with the Internet destination and `dns` set: hotspot sources in `rt_dns_pre`, This Pi in `rt_dns_out`, skipping OpenVPN's mark.
  - [ ] AC1.5 The hotspot forward drops exempt `ct mark 0x5252`. The OpenVPN tail contains `mark 0x5300`. Stored configs' `openvpn.conf` files are regenerated at load, and everything else in VPN and hotspot behaves as before.
  - [ ] AC1.6 Reconcile loads files only when they changed (or when forced), in the order sysctl, nft, ip (sysctl only with ≥1 enabled route). It computes the per-route status and detail and serializes loads. No std mutex is held across `.await`.
  - [ ] AC1.7 No user string reaches a rendered file without being parsed first. `cargo fmt --check && cargo clippy --all-targets -- -D warnings` is clean.

### WP2 — Server: systemd adapter, routes API, wiring, docs
- Owns files: `backend/crates/server/src/net/systemd.rs`, `backend/crates/server/src/net/routing.rs` (new), `backend/crates/server/src/net/mod.rs`, `backend/crates/server/src/routes.rs`, `backend/crates/server/src/state.rs`, `backend/crates/server/src/config.rs`, `backend/crates/server/src/main.rs`, `backend/crates/server/src/error.rs` (only if needed), `backend/crates/server/Cargo.toml`, `backend/README.md`, `backend/deploy/rpi-netmgr.service` (comment only)
- Depends on: WP1
- Tasks:
  - `RoutingBackend` on Linux: three oneshot units through `run_oneshot`. `default_gateways` reads `/proc/net/route` (bounded) with the core parser. `tools_available` checks that the three binaries exist.
  - A non-Linux stub.
  - The 7 routes from the table above.
  - `ROUTES_DIR` config.
  - `AppState.routes`.
  - Startup reconcile (after hotspot/VPN, bounded), and a 5 s route loop with a force every 30 s that stops on shutdown.
  - README: the API, the routing design, prerequisites (`iproute2`, `nftables`, `procps`), DNS and IPv6 limits, a hardware checklist. The service file gets a comment only.
- Acceptance criteria:
  - [ ] AC2.1 The units run only server-generated argv and paths. Non-Linux builds use the stub (`tools_available=false`, apply gives `Unavailable`).
  - [ ] AC2.2 All 7 endpoints exist behind bearer auth with the exact shapes and status codes. `/routes/order` is matched before `/routes/{id}`.
  - [ ] AC2.3 Startup and loop wiring work as described, and the loop exits on shutdown within the existing timeout.
  - [ ] AC2.4 The README is updated, including the checklist: hotspot → Internet via VPN, kill switch, DNS, This Pi, and the app staying reachable on the LAN.
  - [ ] AC2.5 `cargo fmt --check && cargo clippy --all-targets -- -D warnings` is clean, and `deploy/build-arm64.sh` succeeds (or the implementer reports why it couldn't run).

### WP3 — App: models, API client, routes UI
- Owns files: `frontend/lib/models/route.dart` (new), `frontend/lib/api/pi_api_client.dart`, `frontend/lib/features/routes/routes_controller.dart` (new), `frontend/lib/features/routes/routes_section.dart` (new), `frontend/lib/features/routes/route_edit_page.dart` (new), `frontend/lib/features/dashboard/dashboard_page.dart`, `frontend/lib/features/dashboard/dashboard_controller.dart` (only if it needs to expose interfaces, VPN or hotspot data)
- Depends on: none (codes against the API contract; runs in parallel with WP1)
- Tasks: everything under "App".
- Acceptance criteria:
  - [ ] AC3.1 Models parse the contract defensively and serialize request bodies exactly. The client implements the 6 calls with the correct methods, paths and error mapping.
  - [ ] AC3.2 The Routes section shows the ordered routes with summary, status and detail, has the enable switch and drag-to-reorder (calls `/routes/order` and rolls back on failure), and shows the not-available and BLE-only notices.
  - [ ] AC3.3 The edit page supports every source, destination and via option, custom CIDR entry with validation, the kill switch, DNS (shown only when relevant), the This Pi warnings, and delete with confirm.
  - [ ] AC3.4 Polling runs only while needed, stops on dispose, and there is no `setState` after dispose.
  - [ ] AC3.5 `flutter analyze` is clean.

## Out of scope
- IPv6 routing and blocking, and routes over BLE.
- Intercepting DNS of LAN devices, and using VPN-pushed DNS servers.
- Port-based matching (protocol/port), per-device (MAC) sources, and load balancing or failover between targets.
- Turning `ip_forward` off again.

## Risks / notes
- **Not testable off-device.** The nft and ip semantics (priorities, `type route` reroute, DNAT before marking, the conntrack mark crossing tables, NetworkManager's shared-mode nft rules) must be checked with the README checklist on a Pi.
- **ip batch re-apply:** routes are deleted and re-added in one batch. The gap is tiny, and the nft `rt_guard` chain still enforces the kill switch during it.
- **Tunnel start lag:** a newly connected tunnel is used within about 5 s. Until then, kill-switch traffic is dropped.
- **This Pi routes** can cut off the Pi's internet (Block, or a kill switch with the VPN down). Replies to incoming connections and LAN/hotspot traffic stay unaffected. The app warns about this.
- **OpenVPN `mark`:** it needs the tunnel to restart once after the upgrade. Configs with `user nobody` still work, because the socket mark is set before privileges drop.
- **LAN-source routes** only work for devices that use the Pi as their gateway. This is documented in the app and the README.
