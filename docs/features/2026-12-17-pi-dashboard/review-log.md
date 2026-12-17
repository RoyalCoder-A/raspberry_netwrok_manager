# Review log: Pi dashboard and Wi-Fi management

## Round 1
| ID | Sev | Location | Issue | Status |
|----|-----|----------|-------|--------|
| R1 (= V1) | major | frontend/lib/features/dashboard/dashboard_controller.dart:292 | Any HTTP error other than 401 (incl. 503 when NetworkManager is down) falls back to BLE and ends in a misleading "Bluetooth error" `failed` state | FIXED (WP6, round 2) |
| R2 | minor | frontend/lib/features/dashboard/dashboard_page.dart:103 | Cancelling a PIN dialog shown over the open picker pops the picker, leaving the dashboard stuck in `needsPin` | FIXED (WP6, round 2) |
| R3 | minor | frontend/lib/features/wifi/network_picker_controller.dart:197 | The 45 s poll budget ignores how long each status call takes; it can stretch to minutes over BLE | FIXED (WP6, round 2) |
| R4 | minor | backend/crates/server/src/net/nm.rs:772 | An open-network connect may reuse an unbound profile that is active on another interface, which silently disconnects it | FIXED (WP2, round 2) |
| O1 | major | frontend/lib/api/pi_api_client.dart:74 | The HTTP scan has a 5 s client timeout, but the Pi's scan can take longer (SCAN_WAIT is 5 s, plus D-Bus calls) | FIXED (WP4, round 2) |
| O2 | minor | backend/crates/server/src/net/nm.rs:1006 | 5 property `Get` calls per AP; one `GetAll` per AP does the same job | FIXED (WP2, round 2) |
Verdicts: reviewer=FAIL, verifier=FAIL, optimizer=FAIL

## Round 2
| ID | Sev | Location | Issue | Status |
|----|-----|----------|-------|--------|
| — | — | — | No new findings. R1–R4, V1, O1 and O2 confirmed resolved. The optional part of O2 (a cheaper interface check before scan) was withdrawn by the optimizer. | — |
Verdicts: reviewer=PASS, verifier=PASS, optimizer=PASS
