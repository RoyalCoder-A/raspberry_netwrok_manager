# Reset the Pi (and uninstall)
**Request:** Rollback option (or cleanup) so we can rollback everything when wanting to reset the rasp
**Status:** APPROVED

## Goal
From the app, the user can reset a Pi. They pick categories (all checked by default): routes, hotspots, VPNs, freed interfaces, Wi-Fi networks joined through the app, and the forwarding sysctls. The reset reverts everything the app changed in those categories, including leftovers that no longer appear in the stores. `deploy.sh <user>@<host> --uninstall --yes` runs the same full reset and then removes the backend from the Pi completely.

## Decisions / answered questions
- Q: What gets reset? → A: routes, hotspots, VPNs, freed interfaces, Wi-Fi networks joined through the app, and the forwarding sysctls (each one a checkbox).
- Q: Uninstall? → A: Yes. A separate `deploy.sh --uninstall`. It resets everything first, then removes the service, its files and the sudoers helper.
- Q: Trigger? → A: A button in the app (HTTP), and automatically on uninstall.
- Q: Granularity? → A: Checkboxes, all checked by default.
- Lead decisions (change in review if needed):
  - **The app can't cut off its own connection.** Wi-Fi profiles the app created are deleted only if they are **not active right now**. Active ones are kept and listed in the result as "kept: in use". Uninstall also keeps the active ones (`keep_active = true`), because deleting the profile in use would cut off a headless Pi in the middle of the uninstall. The user can remove that profile by hand.
  - **"Joined through the app"** means either:
    - **New profiles:** from now on they carry the NetworkManager tag `user.data` `rpi-netmgr.created=1`.
    - **Old profiles:** wireless profiles whose `connection.id` is exactly `"<ssid> (<interface-name>)"`, which is the format the app has always used.
  - **Sysctls are restored only to known original values.** Before the routes feature first changes `ip_forward` or `rp_filter`, it stores the current values in `ROUTES_DIR/sysctl-original.json`. If the values are already 1/2 at that point (for example on your Pi today), the original counts as *unknown*. A reset then leaves the sysctls alone and says so, because a blind `ip_forward=0` would break Docker and other routers on the Pi. The forwarding checkbox needs Routes to be checked too, because enabled routes need forwarding. The app enforces this, and so does the server (400).
  - **Thorough:** the reset also removes our leftovers that the stores no longer list:
    - all NetworkManager profiles named `rpi-netmgr-hotspot-*`;
    - the systemd units `rpi-netmgr-vpn1..16`;
    - every routes priority and table we own;
    - the nft tables `rpi_netmgr_hotspot` and `rpi_netmgr_routes`.
  - **Runs as a background job**, because stopping VPNs and hotspots can take longer than the 30 s HTTP timeout. `POST /reset` starts it and `GET /reset` reports progress. While it runs, every other change request returns 409 `reset in progress`.
  - **Best effort:** a category that fails doesn't stop the others. Each category reports `ok | partial | failed | skipped` and a detail.
  - **Order:** routes → hotspots → VPNs → freed interfaces → Wi-Fi profiles → sysctls. Hotspots go before freed interfaces, because unfreeing is refused while a hotspot is on.
  - **Not reset:** the API token and the phones paired over BLE (they stay paired), wired/Ethernet profiles, and Wi-Fi profiles the user created outside the app. On uninstall the token and the BLE PIN are deleted. BlueZ bonds are **not** removed, because the app doesn't track which device is which; the README says how to remove them by hand.

## Approach

### Core (`backend/crates/core/src/reset.rs`, new)
- `ResetRequest { routes, hotspots, vpns, free, wifi, forwarding: bool }`.
  - Validation: at least one category must be true, and `forwarding` without `routes` → `InvalidInput`.
  - `ResetRequest::all()` is used for uninstall.
- `ResetReport { categories: Vec<CategoryResult { category, status, detail: Option<String>, removed: u32 }> }`.
- `ResetService` takes `Arc`s of `RouteService`, `HotspotService`, `VpnService` and `WifiService`.
  - `run(req, progress: impl Fn(&ResetProgress))`.
  - It runs the steps in order and calls `progress` before each step, which drives the "current step" shown by `GET /reset`.
- New `reset_all` methods on each service:
  - **`RouteService`**:
    - deletes every route;
    - **always** applies the empty nft and ip state (even with no routes, and with no earlier apply in this process);
    - with `forwarding`, restores `sysctl-original.json` when it is known, then deletes the file.
  - **`HotspotService`**:
    - disables and deletes every stored hotspot (this deletes its profile);
    - deletes the leftover `rpi-netmgr-hotspot-*` profiles (new backend method `ap_profile_ifaces()`);
    - loads the empty firewall, which deletes the table.
  - **`VpnService`**:
    - stops all 16 units (the stop already treats "not loaded" as success);
    - deletes all configs and their directories, including credentials.
  - **`WifiService`**:
    - `reset_free()` unfrees every interface (autoconnect back on);
    - `delete_app_profiles(keep_active: bool)` uses the new backend method `app_profiles() -> Vec<AppProfile { conn, iface, active }>`.
- **Routing** records `sysctl-original.json` (`{"ip_forward":0|1,"rp_filter":0|1|2}` or `{"unknown":true}`) before its first sysctl run. It reads the values with the new port method `read_forwarding() -> (u8, u8)`, which replaces `forwarding_enabled`. Restoring uses the new port method `restore_forwarding(ip_forward, rp_filter)`. The values come from the parsed file and must be in range.

### Server
- **`net/nm.rs`:**
  - New client profiles get the `user` setting `data: {"rpi-netmgr.created": "1"}`.
  - New `app_profiles()`: lists wireless profiles that carry the tag or match the old id pattern, with their interface and whether they're active.
  - New `ap_profile_ifaces()`: lists the hotspot profiles.
- **`net/routing.rs`:** `read_forwarding` (procfs). `restore_forwarding` runs `sysctl -w net.ipv4.ip_forward=<n> net.ipv4.conf.all.rp_filter=<n>`; the integers are rendered by the server. It runs as the oneshot unit `rpi-netmgr-routes-sysctl.service`.
- **Stubs** in `net/mod.rs`.
- **`routes.rs`:**
  - `POST /api/v1/reset`: body `ResetRequest`. Returns 202 `{"reset":ResetState}`, 400 if invalid, 409 if a reset is already running.
  - `GET /api/v1/reset`: 200 `{"reset":ResetState}`.
  - `ResetState = {"state":"idle|running|done","step":"routes"|…|null,"request":ResetRequest|null,"report":ResetReport|null,"started_at","finished_at"}`. The last report stays until the next reset or a restart.
  - **Reset gate:** while `running`, every mutating route except the reset routes returns 409 `{"error":"conflict: reset in progress"}`. The background loops keep running; they read the now-empty stores.
- **`main.rs`: CLI mode `rpi-netmgr-server reset [--all]`.**
  - It reads the same env and config, builds the services, and runs `ResetService::run(ResetRequest::all(), …)` with `keep_active = true` (see Decisions).
  - It prints the report as JSON lines and exits 0 when no category `failed`, else 1.
  - It never starts HTTP or BLE. Only the uninstall helper runs it, after stopping the service.
- **README:** the reset API, the CLI, what is and isn't reset, the sysctl rule, and an uninstall section that also explains how to remove BlueZ bonds by hand. Also a hardware checklist.

### Deploy / uninstall
- **`pi-install.sh`** gets `--uninstall` (`HELPER_VERSION` 4). It runs these steps under the existing lock, logging each step and continuing on errors:
  1. `systemctl stop rpi-netmgr`;
  2. run `/opt/rpi-netmgr/current/rpi-netmgr-server reset --all` with `EnvironmentFile` values loaded (`set -a; . /etc/rpi-netmgr.env`), with a 180 s timeout; if it fails, log it and continue;
  3. disable the service and remove the unit and `daemon-reload`;
  4. `rm -rf /opt/rpi-netmgr /var/lib/rpi-netmgr /etc/rpi-netmgr.env /run/rpi-netmgr` and the staging dir recorded in the deploy config;
  5. finally remove `/etc/sudoers.d/rpi-netmgr`, `/etc/rpi-netmgr-deploy.conf` and the helper itself.
  
  The final output reports each step's result. Nothing is taken from argv beyond the fixed flag.
- **`pi-bootstrap.sh`:** the sudoers rule also allows `--uninstall`.
- **`deploy.sh`:** `<user>@<host> --uninstall --yes`. Without `--yes` it prints what will be removed and exits 2. It doesn't build or upload; it runs `sudo -n helper --uninstall`. If the installed helper is older and has no `--uninstall`, it exits 3 with the bootstrap command, like today. New exit code 9: uninstall finished with errors.
- **`.opencode/skills/deploy-pi/SKILL.md`:** an uninstall section. The agent must confirm with the user through the question tool before it runs `--uninstall --yes`.

### App
- `models/reset.dart`: `ResetRequest`, `ResetState`, `ResetReport`, `CategoryResult`.
- `PiApiClient`: `startReset(req)` and `getReset()`.
- Dashboard: an overflow/menu entry **Reset Pi…** (HTTP only; in BLE-only mode it shows a hint).
- `features/reset/reset_page.dart` and `reset_controller.dart`:
  - six checkboxes, all checked, each with a one-line explanation;
  - Forwarding is disabled unless Routes is checked;
  - a note under Wi-Fi: "Networks in use are kept so the Pi stays reachable";
  - a confirm dialog;
  - then a progress view that polls `GET /reset` every 1 s until `done` (timeout 5 min) and shows the current step;
  - then the report per category, with a status badge, the detail and the count of removed items;
  - "Done" goes back to the dashboard and refreshes it;
  - if a reset is already running when the page opens, it attaches to it.
- Elsewhere in the app, 409 `reset in progress` is shown as "A reset is running on this Pi".

## Work packages
### WP1 — Core: reset orchestration + per-service reset
- Owns files: `backend/crates/core/src/reset.rs` (new), `core/src/lib.rs`, `core/src/routing/{mod,store,model}.rs` (`reset_all`, sysctl original record, port changes), `core/src/hotspot/mod.rs`, `core/src/vpn/mod.rs`, `core/src/vpn/store.rs` (only if needed), `core/src/wifi.rs`, `core/src/free.rs` (only if needed), `core/Cargo.toml`
- Depends on: none
- Tasks: everything under "Core".
- Acceptance criteria:
  - [ ] AC1.1 `ResetRequest` validation (≥1 category; forwarding needs routes) and `ResetRequest::all()`.
  - [ ] AC1.2 The order and best-effort behaviour hold; each category reports status, detail and removed count; progress is reported before each step.
  - [ ] AC1.3 The routes reset always applies the empty nft/ip state. The sysctl original is recorded before the first change, as unknown when the values are already 1/2. Restoring writes only known, in-range values, and an unknown original is skipped with a detail.
  - [ ] AC1.4 The hotspot reset removes stored hotspots, leftover `rpi-netmgr-hotspot-*` profiles and the firewall table. The VPN reset stops all 16 units and deletes configs and credentials. Unfree covers every stored interface.
  - [ ] AC1.5 Wi-Fi profiles: only tagged or exact-old-id profiles are deleted; with `keep_active`, active ones are kept and reported.
  - [ ] AC1.6 No std mutex is held across `.await`, and existing behaviour is otherwise unchanged. `cargo fmt --check && cargo clippy --all-targets -- -D warnings` passes on the core crate.

### WP2 — Server: adapters, reset API, CLI, README
- Owns files: `backend/crates/server/src/net/{nm.rs,routing.rs,hotspot.rs,mod.rs}`, `server/src/routes.rs`, `server/src/state.rs`, `server/src/main.rs`, `server/src/config.rs` (only if needed), `server/src/error.rs` (only if needed), `server/Cargo.toml`, `backend/README.md`
- Depends on: WP1
- Tasks: everything under "Server".
- Acceptance criteria:
  - [ ] AC2.1 New profiles carry the tag. `app_profiles` matches only tagged profiles or the exact old id, and reports `active`. `ap_profile_ifaces` lists `rpi-netmgr-hotspot-*` profiles.
  - [ ] AC2.2 `read_forwarding` and `restore_forwarding` use procfs and the oneshot unit; the values are integers rendered by the server; the stubs compile.
  - [ ] AC2.3 `POST`/`GET /reset` follow the contract: 202, 400 and 409, the background job, the progress step, and the last report kept. The reset gate returns 409 on every other mutating route while a reset runs.
  - [ ] AC2.4 `rpi-netmgr-server reset --all` runs the full reset without HTTP or BLE, prints the report and exits 0 or 1.
  - [ ] AC2.5 The README is updated: API, CLI, scope, the sysctl rule, uninstall, BlueZ bonds, checklist.
  - [ ] AC2.6 `cargo fmt --check && cargo clippy --all-targets -- -D warnings` passes, and `deploy/build-arm64.sh` succeeds.

### WP3 — Deploy: uninstall
- Owns files: `backend/deploy/pi-install.sh`, `backend/deploy/pi-bootstrap.sh`, `backend/deploy/deploy.sh`, `.opencode/skills/deploy-pi/SKILL.md`
- Depends on: none (it uses the CLI contract `rpi-netmgr-server reset --all`)
- Tasks: everything under "Deploy / uninstall".
- Acceptance criteria:
  - [ ] AC3.1 `--uninstall` is allowed by sudoers, and `HELPER_VERSION` is bumped so `deploy.sh` asks for the bootstrap.
  - [ ] AC3.2 The helper stops the service, runs the reset with the env loaded and a timeout, and removes every listed path and the unit. It removes the sudoers rule, the deploy config and itself last. It continues on errors and reports each step. No input comes from argv or the environment beyond the fixed flag.
  - [ ] AC3.3 `deploy.sh --uninstall` needs `--yes`, doesn't build, and maps results to exit codes (new code 9).
  - [ ] AC3.4 The skill documents uninstall, including the confirmation through the question tool.
  - [ ] AC3.5 `bash -n` and `shellcheck` (if available) are clean on the three scripts.

### WP4 — App: Reset Pi page
- Owns files: `frontend/lib/models/reset.dart` (new), `frontend/lib/api/pi_api_client.dart`, `frontend/lib/features/reset/{reset_page,reset_controller}.dart` (new), `frontend/lib/features/dashboard/dashboard_page.dart`, plus the error-text helpers in `features/{vpn,hotspot,routes}/*_controller.dart` only for the 409 text, if they can't share one helper
- Depends on: none
- Tasks: everything under "App".
- Acceptance criteria:
  - [ ] AC4.1 Models and client calls match the contract, and parsing is defensive.
  - [ ] AC4.2 Checkboxes are all on by default, forwarding depends on routes, the notes are shown, and the confirm dialog appears before the reset starts.
  - [ ] AC4.3 Progress polling (1 s, 5 min cap), attaching to a reset that is already running, and the report view all work. There is no `setState` after dispose.
  - [ ] AC4.4 A BLE-only hint is shown, and 409 `reset in progress` is turned into a readable message.
  - [ ] AC4.5 `flutter analyze` is clean.

## Out of scope
- Removing BlueZ bonds or paired phones, rotating the API token without uninstalling, resetting wired/Ethernet or user-made profiles, a factory reset of the OS, and starting a reset over BLE.

## Risks / notes
- **Not tested on a Pi:** NetworkManager `user.data` support (NM ≥ 1.8; the Pi has a recent NM), the profile matching, and the uninstall script. These go on the README checklist.
- **Unknown sysctl original on your Pi:** `ip_forward` and `rp_filter` are already 1/2 there, so a reset will report "original unknown, left as is" until the backend is reinstalled.
- **Uninstall removes the helper itself.** A failure after that point needs a manual fix; that's why the helper deletes itself last.
