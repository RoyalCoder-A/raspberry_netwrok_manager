# Review log: Reliable Pi presence detection (+ pairing fix)

## Round 1
| ID | Sev | Location | Issue | Status |
|----|-----|----------|-------|--------|
| R1 (= V1) | minor | frontend/lib/features/pi_list/pi_list_page.dart:63-107 | While `stop()` is awaited before Add Pi or Manage, the page still accepts taps. A second push or a rescan can start a scan that races discovery or the BLE connect | FIXED (WP2, round 2) |
| O1 | minor | frontend/lib/features/pi_list/pi_list_controller.dart:88 | With early stop, repeated Rescan/pull-to-refresh can exceed Android's 5 scan starts in 30 s; the throttled scan sees nothing and marks Pis "Not in range" | FIXED (WP2, round 2) |
| R2 | minor | backend/crates/server/src/ble/agent.rs:12-17, backend/README.md | Re-pairing with a stale bond on the Pi is rejected by bluetoothd (JustWorksRepairing=never) before the agent is asked; not documented | FIXED (WP3, round 2) |
Verdicts: reviewer=FAIL, verifier=FAIL, optimizer=FAIL

## Round 2
| ID | Sev | Location | Issue | Status |
|----|-----|----------|-------|--------|
| — | — | — | No new findings. R1/V1, R2 and O1 confirmed resolved. The optimizer accepted the remaining case (deliberate repeated taps after each completed scan). | — |
Verdicts: reviewer=PASS, verifier=PASS, optimizer=PASS
