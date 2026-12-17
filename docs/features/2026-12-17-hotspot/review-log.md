# Review log — Wi-Fi hotspot

## Round 1
| ID | Sev | Location | Issue | Status |
|----|-----|----------|-------|--------|
| R1 | major | core/src/discovery.rs:62 (`select_ip`), server routes.rs `/network`, ble/gatt.rs IP char | Hotspot gateway `10.42.k.1` can be reported as the Pi's IP (e.g. wlan0 hotspot + wlan1 uplink) → app loses the Pi | OPEN → WP2 |
| R2 | minor | frontend dashboard_page.dart `_card` | Hotspot enabled on a non-free iface: buttons disabled but no way to turn it off | OPEN → WP3 |
| R3 | minor | pi_api_client.dart `hotspotActionTimeout` 15 s vs server worst case (5 s + 15 s) | App times out while the action still completes | OPEN → WP3 (app timeout > server 30 s layer) |
| V1 | minor | network_picker_controller.dart, dashboard_controller.dart, pi_api_client.dart `_conflictKind` | `hotspot is on` conflict shown as "Connect another interface first" (BLE) / "already switching" (HTTP connect) | OPEN → WP3 |
| O1 | minor | server net/hotspot.rs:208, core hotspot/mod.rs view | `stations` re-runs `ap_state` → duplicate NM enumeration per hotspot view | OPEN → WP2 (core + server) |
| O2 | minor | server net/nm.rs `apply_ap_profile`/`activate_ap` via reconcile | Failed hotspot rewrites unchanged NM keyfile every 30 s (SD wear) | OPEN → WP2 |
| O3 | minor | server net/nm.rs `deactivate_ap` wait loop | Polls full device enumeration every 200 ms; poll known active connection instead | OPEN → WP2 |
Verdicts: reviewer=FAIL, verifier=FAIL, optimizer=FAIL

All round-1 findings FIXED (confirmed RESOLVED in round 2).

## Round 2
| ID | Sev | Location | Issue | Status |
|----|-----|----------|-------|--------|
| R4 | minor | core/src/hotspot/mod.rs:559 `configure` (reachable from panel Settings on non-free card since R2 fix) | Enabled `configure` re-activates the AP without checking the iface is free → could replace the uplink | OPEN → WP2 (backend owner) |
| O4 | minor | core/src/hotspot/mod.rs:811 `sync_firewall` → store.rs:232 `write_firewall` | Unchanged `firewall.nft` rewritten + fsynced every 30 s (SD wear) | OPEN → WP2 (backend owner) |
Verdicts: reviewer=FAIL, verifier=PASS, optimizer=FAIL

R4 and O4 FIXED (confirmed RESOLVED in round 3).

## Round 3
No findings. R4, O4 confirmed RESOLVED; all earlier findings stay resolved.
Verdicts: reviewer=PASS, verifier=PASS, optimizer=PASS
