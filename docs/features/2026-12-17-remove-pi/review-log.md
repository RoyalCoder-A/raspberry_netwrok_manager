# Review log — Remove Pi by swiping its card

## Round 1
| ID | Sev | Location | Issue | Status |
|----|-----|----------|-------|--------|
| R1 | minor | frontend/lib/features/pi_list/pi_list_page.dart:226 | Row `Semantics` with custom "Remove" action lacks `container: true`; action may merge into a parent node (AC1.8) | FIXED (round 2) |
| R2 | minor | frontend/lib/features/pi_list/pi_list_controller.dart:119 | Comment wrongly says re-add overwrites secrets; re-add mints a new id, so failed delete leaves orphaned secrets | FIXED (round 2) |
Verdicts: reviewer=FAIL, verifier=PASS, optimizer=PASS

## Round 2
| ID | Sev | Location | Issue | Status |
|----|-----|----------|-------|--------|
| — | — | — | No findings; R1, R2 confirmed resolved | — |
Verdicts: reviewer=PASS, verifier=PASS, optimizer=PASS
