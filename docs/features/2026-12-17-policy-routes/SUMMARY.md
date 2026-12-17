# Policy routes (source → destination via VPN / interface / block)
**Date:** 2026-12-17 · **Rounds:** 2 · **Status:** Done

## What
A Pi's dashboard has a **Routes** section. It holds an ordered list of routes, where the first match wins; you reorder by dragging and switch each route on or off. Each route sends traffic from **sources** to **destinations** **via** a VPN tunnel or an uplink interface, or blocks it.
- **Sources:** This Pi, All hotspots, a Hotspot (per interface), a Local network (per interface), or custom IPv4 addresses/CIDRs.
- **Destinations:** Internet, a Local network, or custom CIDRs.
- **Per route:**
  - a kill switch: drop matching traffic while the target is down, or fall back to normal routing;
  - a DNS server: hotspot clients' DNS, and for This Pi the Pi's own DNS, follows the route.

## How
- **Core domain:** `backend/crates/core/src/routing/`
  - `model.rs`: validation.
  - `store.rs`: `ROUTES_DIR/routes.json`.
  - `snapshot.rs`: live aliases from if-addrs and `/proc/net/route`.
  - `render.rs`: pure nft and `ip -batch` rendering.
  - `mod.rs`: `RouteService`, reconcile, per-route status.
- **Mechanism:** nft table `ip rpi_netmgr_routes`.
  - DNS DNAT runs first, then matching in `rt_mark_pre` / `rt_mark_out`. Each route sets fwmark `0x52NN` and ct mark `0x5252`, or drops for Block.
  - Then masquerade, plus an `rt_guard` chain that enforces the kill switch.
  - ip rules `fwmark 0x52NN lookup 10NN` (priority 10000+position) point to per-route tables, with `unreachable default` when the kill switch is on.
  - Traffic to the Pi itself, replies to incoming connections and OpenVPN's own packets (socket mark `0x5300`) are never matched.
  - Internet excludes the Pi's connected subnets, 127/8, multicast and broadcast.
- **Hotspot isolation:** `core/src/hotspot/firewall.rs`, new `route_allowed` chain.
  - Forwarded packets from a hotspot pass only with a current route mark, and replies only with ct mark `0x5252`.
  - Removing a route cuts its flows at the next packet.
  - Spoofed hotspot sources are never marked.
- **OpenVPN:** the server-owned tail gains `mark 21248`. Configs are regenerated at startup (`core/src/vpn/`).
- **Server:** `server/src/net/routing.rs` runs `ip -force -batch`, `nft -f` and `sysctl` as systemd transient oneshot units, so the server still spawns no process.
  - Startup reconcile, then a 5 s loop that loads only on change, with a forced reload every 30 s.
  - Failed loads aren't hammered, and loop logs are deduplicated.
- **API:** `server/src/routes.rs` adds `GET/POST /routes`, `PUT/DELETE /routes/{id}`, `POST /routes/{id}/enable|disable` and `PUT /routes/order`.
- **App:** `frontend/lib/models/route.dart` and `frontend/lib/features/routes/*` (section, controller, edit page), wired into `dashboard_page.dart`.

## Changed files
- `backend/crates/core/src/routing/*` (new), `lib.rs`, `Cargo.toml` (`futures-util`): the routing domain
- `backend/crates/core/src/hotspot/{firewall,mod}.rs`: `route_allowed` exemption, `subnets()`
- `backend/crates/core/src/vpn/{sanitize,mod,store}.rs`: socket mark, `config_names()`, conf regeneration
- `backend/crates/server/src/net/{routing.rs (new),mod.rs,systemd.rs}`, `routes.rs`, `state.rs`, `config.rs`, `main.rs`: runner, stub, API, `ROUTES_DIR`, loop
- `backend/README.md`, `backend/deploy/rpi-netmgr.service` (comment only): docs, checklist
- `frontend/lib/models/route.dart`, `frontend/lib/features/routes/*` (new), `api/pi_api_client.dart`, `features/dashboard/dashboard_page.dart`: UI

## How to use / test
- On the Pi: `sudo apt install iproute2 nftables procps`, then deploy (`deploy-pi` skill). Restart running VPN tunnels once, so they pick up the socket mark.
- In the app: open a Pi → **Routes** → **Add route**. Example: sources Hotspot wlan1 → destination Internet → via VPN "Home", kill switch on, DNS 1.1.1.1.
- Checks: `cd backend && cargo fmt --check && cargo clippy --all-targets -- -D warnings && deploy/build-arm64.sh` (all pass, Linux clippy included); `cd frontend && flutter analyze` (clean).
- Hardware: follow the "Policy routes checklist" in `backend/README.md`.

## Notes
- **Not tested on a Pi.** The nft and iproute2 behaviour (including `ip rule flush priority`, the `type route` reroute, and the interplay with NetworkManager's shared mode) must be checked with the README checklist.
- **Changes from the plan:**
  - The **Hotspot destination was removed** (R2): NetworkManager's shared-mode reject makes hotspot clients unreachable from other networks.
  - The ip batch uses a cleanup sequence that can't fail.
  - The model class is `PolicyRoute`.
  - This Pi DNS redirection is only active while the target is up.
  - The app doesn't pre-fill DNS for This Pi.
- **Known limits:**
  - IPv4 only.
  - LAN sources only work for devices that use the Pi as their gateway, and their DNS isn't intercepted.
  - A newly connected tunnel is used within about 5 s.
  - **This Pi via VPN:** use an IP for the VPN's `remote` and avoid `persist-tun`, or the tunnel may not reconnect while the route blocks traffic (documented in the app and README).
- No automated tests (project rule).
