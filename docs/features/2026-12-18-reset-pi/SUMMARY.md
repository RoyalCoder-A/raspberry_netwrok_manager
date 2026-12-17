# Reset the Pi (and uninstall)
**Date:** 2026-12-18 · **Rounds:** 2 · **Status:** Done

## What
- **Reset Pi…** (dashboard menu) reverts what the app changed on the Pi. You choose the categories with checkboxes, all checked by default: routes, hotspots, VPNs, freed interfaces, Wi-Fi networks joined through the app, and the forwarding sysctls.
- The reset runs in the background on the Pi. The app shows each step, then a report for each category.
- `deploy.sh <user>@<host> --uninstall --yes` runs the same full reset and then removes the backend from the Pi completely.

## How
- **Core:**
  - `backend/crates/core/src/reset.rs`: `ResetService` runs routes → hotspots → VPNs → freed interfaces → Wi-Fi → forwarding. If a category fails, the others still run. Each category reports `ok|partial|failed|skipped` and how many items it removed.
  - Each service has its own `reset_all`, which also removes our leftovers that the stores no longer list:
    - routes: the empty nft table and ip state are always applied;
    - hotspots: leftover `rpi-netmgr-hotspot-*` profiles and the firewall table;
    - VPNs: all 16 units are stopped in parallel, then configs and credentials are deleted;
    - freed interfaces: each one is unfreed;
    - Wi-Fi: only profiles the app created are deleted.
- **Sysctls:** the original `ip_forward`/`rp_filter` values are written to `ROUTES_DIR/sysctl-original.json` before the first change. They are restored only if they were known, and only once the routes are gone.
- **Wi-Fi profiles:** "created by the app" means the profile has the new NetworkManager tag `user.data rpi-netmgr.created=1`, or it has the exact old name `"<ssid> (<iface>)"`. Profiles in use are always kept, so the Pi stays reachable.
- **Server:**
  - `routes.rs`: `POST/GET /api/v1/reset`, run as a background job with progress.
  - A reset gate (a tokio `RwLock`): requests already running finish first, and any new change gets 409 `reset in progress`.
  - `main.rs`: CLI `rpi-netmgr-server reset --all`.
  - `net/nm.rs`: tagging and profile listing. `net/routing.rs`: read and restore the sysctls.
- **Uninstall:** `pi-install.sh --uninstall` (helper v4).
  - The reset runs through `systemd-run` with the service's `EnvironmentFile`, and only with a binary that supports the reset mode.
  - Then it removes the service, `/opt/rpi-netmgr`, `/var/lib/rpi-netmgr`, the env file and the staging folder.
  - It removes the sudoers rule and the helper itself last. A dropped SSH session doesn't stop it.
- **App:** `frontend/lib/features/reset/*` and `models/reset.dart`. The page offers the checkboxes (forwarding needs routes), asks for confirmation, then polls every 1 s and shows the report. Every screen maps the 409 to "A reset is running on this Pi".

## Changed files
- `backend/crates/core/src/{reset.rs (new), lib.rs, routing/{mod,store}.rs, hotspot/mod.rs, vpn/{mod,store}.rs, wifi.rs}`
- `backend/crates/server/src/{net/{nm,hotspot,routing,mod}.rs, state.rs, routes.rs, main.rs}`, `backend/README.md`
- `backend/deploy/{pi-install.sh, pi-bootstrap.sh, deploy.sh}`, `.opencode/skills/deploy-pi/SKILL.md`
- `frontend/lib/{models/reset.dart (new), features/reset/* (new), api/pi_api_client.dart, features/dashboard/*, features/wifi/{wifi_transport,network_picker_controller}.dart, features/{vpn,hotspot,routes}/*_controller.dart}`

## How to use / test
- **App:** open a Pi → ⋮ → **Reset Pi…** → choose categories → confirm.
- **Uninstall:** `backend/deploy/deploy.sh <user>@<host> --uninstall --yes`.
  - If it exits 3, the helper is too old: run a normal deploy, run the bootstrap it prints, then uninstall again.
  - Exit 7 means the uninstall didn't run and is safe to retry. Exit 9 means it finished with errors; don't retry.
- **Checks:** `cargo fmt --check`, clippy (macOS and Linux arm64), `deploy/build-arm64.sh`, `flutter analyze`, and `bash -n`/`shellcheck` all pass.
- **Hardware:** follow the reset and uninstall checklist in `backend/README.md`.

## Notes
- **Not tested on a Pi:** the NetworkManager tag round-trip, profile matching, sysctl restore, `systemd-run` under the helper, and the uninstall itself.
- **Your Pi:** `ip_forward` and `rp_filter` are already 1/2, so a forwarding reset will report "original unknown; left as is".
- **Uninstall keeps the Wi-Fi profile in use** (a change from the first plan draft), so the Pi isn't cut off halfway through.
- **The reset gate covers HTTP only.** BLE Wi-Fi commands aren't blocked during a reset.
- **Not reset:** the API token (deleted on uninstall), paired phones and BlueZ bonds (the README explains how to remove them by hand), and profiles you made yourself.
- The first deploy after this needs the one-time bootstrap again (helper v4).
- No automated tests (project rule).
