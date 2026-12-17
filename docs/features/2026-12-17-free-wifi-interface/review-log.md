# Review log: Free a Wi-Fi interface

## Round 1
| ID | Sev | Location | Issue | Status |
|----|-----|----------|-------|--------|
| R1 | minor | backend/crates/core/src/wifi.rs:605 (also :532) | `unfree` / connect-unfree removes the store entry before `set_autoconnect(true)`; if that call fails, the interface stays disconnected but is no longer marked free, so "Use again" disappears and the reconciler ignores it | FIXED (WP1, round 2) |
| R2 | minor | backend/crates/core/src/wifi.rs:575-586 | The safety-rule check and the store insert take the store lock separately, so concurrent frees of two interfaces can both pass and leave the Pi without an uplink | FIXED (WP1, round 2) |
Verdicts: reviewer=FAIL, verifier=PASS, optimizer=PASS

## Round 2
| ID | Sev | Location | Issue | Status |
|----|-----|----------|-------|--------|
| — | — | — | No new findings. R1 and R2 confirmed resolved. | — |
Verdicts: reviewer=PASS, verifier=PASS, optimizer=PASS
