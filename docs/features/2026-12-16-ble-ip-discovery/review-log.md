# Review log — BLE IP discovery

## Round 1
| ID | Sev | Location | Issue | Status |
|----|-----|----------|-------|--------|
| R1 | major | backend/deploy/rpi-netmgr.service:15 | `Requires=bluetooth.service` stops the HTTP API when bluetooth is stopped or restarted; `Restart=on-failure` doesn't bring it back (conflicts with AC2.8). Plan text updated to `Wants=`. | FIXED (round 2) |
| R2 | minor | backend/crates/server/src/ble/gatt.rs:350 | Race between revoke and `watched.remove`: a re-auth landing between the two steps gets no disconnect watcher | FIXED (round 2) |
| R3 | minor | backend/crates/server/src/ble/agent.rs:14, README | Re-pairing after the phone forgets its bond fails (BlueZ `JustWorksRepairing`); recovery not documented | FIXED (round 2) |
| R4 | minor | backend/deploy/rpi-netmgr.service:17 | Runs as root with the full capability bounding set it doesn't need | FIXED (round 2) |
| V1 | minor | backend/README.md:61 | Env var parsing rules from WP2 not documented (BLE_ENABLED values, blank device name, empty iface) | FIXED (round 2) |
| V2 | minor | core/server Cargo.toml | `serde_json` is shared by two crates but not declared in `[workspace.dependencies]` | FIXED (round 2) |
Verdicts: reviewer=FAIL, verifier=FAIL, optimizer=PASS

## Round 2
| ID | Sev | Location | Issue | Status |
|----|-----|----------|-------|--------|
| — | — | — | No new findings; R1–R4, V1, V2 confirmed resolved | — |
Verdicts: reviewer=PASS, verifier=PASS, optimizer=PASS
