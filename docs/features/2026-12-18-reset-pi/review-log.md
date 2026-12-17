# Review log — Reset the Pi (and uninstall)

## Deviations reported by implementers (input to round 1)
- Lead: uninstall/CLI uses `keep_active = true` (plan updated), so a headless Pi isn't cut off mid-uninstall.
- WP1:
  - `reset_all()` and `reset_forwarding()` are separate; forwarding runs last, only if routes were `ok`.
  - An unknown or failed sysctl record → `skipped`. If the record can't be written, forwarding isn't enabled.
  - VPN configs are deleted even if their units fail to stop (`partial`).
  - Active Wi-Fi profiles that were kept → `partial`.
  - Unselected categories → `skipped` "not selected".
- WP2:
  - `ap_profile_ifaces` doesn't filter names (core validates them).
  - The CLI ignores BLE config and prints JSON lines. Internal timeout: 170 s.
  - The reset gate covers HTTP only; BLE Wi-Fi commands aren't gated.
- WP3:
  - For uninstall, exit 3 asks for a normal deploy first (the staging dir may hold the old helper).
  - The helper ignores HUP/PIPE, so a dropped SSH session doesn't abort the uninstall.
  - Leftover `rpi-netmgr-*` units are stopped as best effort.
  - The env file must be a root-owned, root-writable regular file.
- WP4:
  - Wi-Fi connect, free and unfree also map the 409 to the reset message (the scope grew to include the Wi-Fi transport and controllers).

## Round 1
| ID | Sev | Location | Issue | Status |
|----|-----|----------|-------|--------|
| O1 | major | core/vpn/mod.rs reset_all | 16 VPN stops run one after another (up to 160 s), so the reset can exceed the CLI's 170 s timeout during uninstall | OPEN |
| R1 | minor | server routes.rs reset_gate | Change requests already running when the reset starts can race it (orphaned VPN dir, route re-added after clear) | OPEN |
| R2 | minor | deploy/pi-install.sh | The env file is sourced with bash `.`, unlike systemd's EnvironmentFile rules | OPEN |
| R3 | minor | deploy/pi-install.sh, deploy.sh | An old binary (after a rollback) runs the full server instead of `reset` | OPEN |
| R4 | minor | deploy.sh, SKILL.md | Every helper failure maps to exit 9, even when nothing was removed | OPEN |
Verdicts: reviewer=FAIL, verifier=PASS, optimizer=FAIL
Fixes before round 2: O1 (join_all over the stops), R1 (reset_lock RwLock drain), R2 (systemd-run with EnvironmentFile), R3 (binary checked for its reset usage string), R4 (exit 3→9, other→7, 255→1); README synced.

## Round 2
| ID | Sev | Location | Issue | Status |
|----|-----|----------|-------|--------|
| O1 | major | core/vpn/mod.rs | Sequential VPN stops | FIXED (round 2) |
| R1 | minor | server routes.rs | Requests already running raced the reset | FIXED (round 2) |
| R2 | minor | deploy/pi-install.sh | The env file was sourced by the shell | FIXED (round 2) |
| R3 | minor | deploy/pi-install.sh | An old binary could start the full server | FIXED (round 2) |
| R4 | minor | deploy.sh, SKILL.md | Exit 9 was used for every helper failure | FIXED (round 2) |
No new findings.
Verdicts: reviewer=PASS, verifier=PASS, optimizer=PASS
