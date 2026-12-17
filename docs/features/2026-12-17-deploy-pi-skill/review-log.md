# Review log — Deploy to Pi skill

## Round 1
| ID | Sev | Location | Issue | Status |
|----|-----|----------|-------|--------|
| R1 | minor | backend/deploy/pi-install.sh:32,373 | The root helper's lock file is in world-writable `/run/lock`. Any user can block deploys or make them fail (pre-create the file or hold the flock). | FIXED (round 2) |
| R2 | minor | backend/deploy/pi-install.sh:307,218 | A failure between `switch_current` and `restart` (daemon-reload, enable, unit install, env file) exits under `set -e` without rolling back. The new release stays installed but unverified. | FIXED (round 2) |
| O1 | minor | backend/deploy/deploy.sh:78 | 6 separate SSH handshakes per deploy (~2–5 s on a Pi 3). Use a ControlMaster connection and drop the redundant `remote true`. | FIXED (round 2) |
Verdicts: reviewer=FAIL, verifier=PASS, optimizer=FAIL

## Round 2
| ID | Sev | Location | Issue | Status |
|----|-----|----------|-------|--------|
| — | — | — | No new findings. R1, R2 and O1 confirmed resolved. The implementer also fixed lock-fd inheritance by systemctl children (`9>&-`), found in its end-to-end test. | — |
Verdicts: reviewer=PASS, verifier=PASS, optimizer=PASS
