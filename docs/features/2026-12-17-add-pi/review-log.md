# Review log — Add new Pi

## Round 1
| ID | Sev | Location | Issue | Status |
|----|-----|----------|-------|--------|
| R1 | minor | frontend/lib/features/add_pi/add_pi_page.dart:45-49,272-303 | The name dialog can be closed (barrier tap or back) during a save. The Pi is saved, but the page doesn't pop with it, so the list never reloads | FIXED (round 2) |
| V1 | major | frontend/lib/features/pi_list/pi_list_page.dart:54-65, add_pi_page.dart:44-50, pi_discovery.dart:262-276 | The discovery scan's late stopScan (from the isScanning listener or the cancel in dispose) kills the list's new presence scan after an add, so the new Pi shows Unavailable | FIXED (round 2) |
| V2 | minor | frontend/lib/features/pi_list/pi_list_page.dart:63-64 | Opening Add Pi replaces a running presence scan. Back without adding doesn't rescan, so statuses stay stale | FIXED (round 2) |
Verdicts: reviewer=FAIL, verifier=FAIL, optimizer=PASS

## Round 2
| ID | Sev | Location | Issue | Status |
|----|-----|----------|-------|--------|
| R2 | minor | frontend/lib/features/add_pi/add_pi_page.dart:52-56, pi_list_page.dart `_openAddPi` | While `_pick` awaits `stop()` after a save, the page stays interactive. Back pops with null, so the list calls rescan() instead of load() and the saved Pi is missing. A row tap opens a second dialog, which the later pop(added) closes instead of the page | FIXED (round 3) |
Verdicts: reviewer=FAIL, verifier=PASS, optimizer=PASS
Notes: the `PiDiscovery.idle()` contract addition is accepted as part of the V1 fix.

## Round 3
| ID | Sev | Location | Issue | Status |
|----|-----|----------|-------|--------|
| — | — | — | No new findings. R1, R2, V1 and V2 confirmed resolved | — |
Verdicts: reviewer=PASS, verifier=PASS, optimizer=PASS
