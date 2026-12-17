# OpenVPN configs (with HTTP proxy)
**Date:** 2026-12-17 · **Rounds:** 4 · **Status:** Done

## What
The Pi dashboard has a VPN section. From it you can upload `.ovpn` files, see every config with its live state and tunnel IP, connect or disconnect each one, and edit or delete configs. Several tunnels can be up at once. A tunnel never becomes the default gateway and never changes DNS. Each config can reach its VPN server through an HTTP proxy, optionally with Basic auth. Connected tunnels come back after a reboot.

## How
- **Sanitizer (security boundary)** — `backend/crates/core/src/vpn/sanitize.rs`. Uploaded configs go through an allow-list: script, DNS and default-route lines are dropped and reported, and file paths and unknown directives are rejected (400). The kept directives are written out again from their checked tokens. The line limits match OpenVPN's. The server adds its own tail to every config:
  - a fixed `dev rvpn<id>` device;
  - `script-security 1`;
  - a pull-filter allow-list: only plainly written IPv4 subnet `route` lines are accepted, and everything else starting with `r`/`d`/`b` is dropped, including all IPv6 routes, redirects and DNS, escaped or not.
- **Store** — `vpn/store.rs` and `fsutil.rs`. Everything lives in `VPN_DIR` (default `/var/lib/rpi-netmgr/vpn`, mode 0700). Writes are atomic and files are 0600, credentials included. IDs run from 1 to 16.
- **Service** — `vpn/mod.rs`. Handles create, update, connect, disconnect, delete and reconcile, with a busy guard per id. A tunnel's state comes from its systemd unit state plus the device's IPv4 address.
- **Runner** — `backend/crates/server/src/net/systemd.rs`. One transient unit `rpi-netmgr-vpn<id>.service` per config, started over systemd D-Bus. The server itself spawns no processes. The startup check and the existing 30 s loop reconnect configs that should be up.
- **API** — `routes.rs`. Six bearer-protected routes under `/api/v1/vpn`. Passwords never appear in responses or logs.
- **App** — `frontend/lib/features/vpn/*` and `models/vpn.dart`. The VPN section has one toggle per config. The add/edit page has a file picker, credentials and proxy settings. The list refreshes every 2 s while a tunnel is connecting.

## Changed files
- `backend/crates/core/src/{fsutil.rs, vpn/mod.rs, vpn/sanitize.rs, vpn/store.rs}` (new) — the VPN domain
- `backend/crates/core/src/{free.rs, lib.rs}` — use `fsutil`, export `vpn`
- `backend/crates/server/src/net/systemd.rs` (new) and `net/mod.rs` — systemd runner and non-Linux stub
- `backend/crates/server/src/{routes.rs, state.rs, config.rs, main.rs}` — routes, `VPN_DIR`, startup reconnect, reconcile loop
- `backend/README.md`, `backend/deploy/rpi-netmgr.service` — docs and checklist; unit file comment only
- `frontend/pubspec.{yaml,lock}` — `file_picker`
- `frontend/lib/models/vpn.dart`, `frontend/lib/features/vpn/{vpn_controller,vpn_section,vpn_edit_page}.dart` (new) — app UI
- `frontend/lib/api/pi_api_client.dart`, `frontend/lib/features/dashboard/{dashboard_page,dashboard_controller}.dart` — client calls and dashboard wiring

## How to use / test
- On the Pi: `sudo apt install openvpn`, then deploy (`deploy-pi` skill). The app shows a notice when openvpn is missing.
- In the app: open a Pi → **VPN** → **Add VPN** → pick the `.ovpn` file, enter credentials if the config needs them and optionally a proxy → upload → use the toggle to connect.
- API: `GET/POST /api/v1/vpn`, `PATCH/DELETE /api/v1/vpn/{id}`, `POST /api/v1/vpn/{id}/connect|disconnect`.
- Manual checklist: `backend/README.md` → "OpenVPN checklist". It includes checking that the default route and DNS stay unchanged after a plain and an escaped `redirect-gateway` push.

## Notes
- **Accepted risk (your decision):** a VPN server can still push a single wide IPv4 route (/1–/7). Pushed IPv6 routes are all dropped.
- **Changes from the plan:**
  - `route-ipv6` lines without `/len` are rejected, and `auth-user-pass <file>` requires credentials.
  - Lines containing `<` inside inline blocks are rejected.
  - Using a proxy requires a TCP config, and a config without `proto` counts as UDP.
  - The app waits up to 15 s for VPN actions.
  - A failed tunnel's toggle shows as off.
- **Doc wording:** the reviewer noted that OpenVPN 2.6 rejects `r\edirect-gateway` outright ("Bad backslash usage") rather than reading it as `redirect-gateway`. The code comment and README wording overstate the 2.6 behavior, but the filter is still correct as defense in depth.
- **Not tested on a real Pi.** The arm64 build and Linux clippy passed in round 1, and the later changes were core-only and README-only. `StartTransientUnit` relies on polkit allowing root, which the README checklist covers.
- Out of scope: VPN over BLE, `tap` mode, encrypted private keys, and using the tunnels (hotspot, forwarding).
