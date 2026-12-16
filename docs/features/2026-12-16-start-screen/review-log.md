# Review log — Start screen

## Round 1
| ID | Sev | Location | Issue | Status |
|----|-----|----------|-------|--------|
| R1 | major | frontend/lib/ble/presence_scanner.dart:186 | `androidCheckLocationServices: false` makes scans on Android ≤11 with location off return nothing, and no notice explains why (the plugin already skips the check on 12+). The "location services" error isn't mapped. | FIXED (round 2) |
| R2 | minor | frontend/lib/features/pi_list/pi_list_page.dart:168 | Permission-denied copy is Android-only ("Nearby devices"). Wrong on iOS. | FIXED (round 2) |
| V1 | minor | frontend/lib/features/pi_list/large_app_bar.dart:27 | The collapsed large app bar doesn't gain `shadow-sm` as the TopAppBar spec requires. | FIXED (round 2) |
Verdicts: reviewer=FAIL, verifier=FAIL, optimizer=PASS

## Round 2
| ID | Sev | Location | Issue | Status |
|----|-----|----------|-------|--------|
| — | — | — | No new findings. R1, R2 and V1 confirmed resolved. | — |
Verdicts: reviewer=PASS, verifier=PASS, optimizer=PASS
