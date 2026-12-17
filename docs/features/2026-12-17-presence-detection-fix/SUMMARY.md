# Reliable Pi presence detection and pairing fix
**Date:** 2026-12-17 · **Rounds:** 2 · **Status:** Done

## What
The start screen now shows a nearby Pi as **Available** reliably. Before, PI1 was shown as "Not in range" even though Add Pi found it. **Manage** no longer fails with "Bluetooth error", because the Pi now accepts the phone's plain "Pair?" (Just Works) pairing instead of rejecting it.

## How
- **Faster advertising:** the Pi advertises every 100–150 ms instead of BlueZ's default of about 1.28 s. On a Pi 3, Wi-Fi and Bluetooth share one radio, so many advertisements were lost. `ADV_MIN_INTERVAL`/`ADV_MAX_INTERVAL` are in `backend/crates/server/src/ble/mod.rs` and used in `gatt.rs`.
- **Own pairing agent:** `backend/crates/server/src/ble/agent.rs` implements `org.bluez.Agent1` over zbus with capability `NoInputNoOutput`, registered as the default agent.
  - It accepts RequestAuthorization and RequestConfirmation.
  - It rejects PIN, passkey and service-authorization requests.
  - It unregisters when dropped.
  - Why not bluer's agent: it rejected every request whose handler wasn't set, and setting any handler switches the capability to `DisplayYesNo`, which shows a 6-digit code.
- **Streaming presence scan** (`frontend/lib/ble/presence_scanner.dart`, `features/pi_list/pi_list_controller.dart`):
  - A Pi turns Available on its first sighting.
  - The scan stops early once every saved Pi has been seen; otherwise it gives up after 15 s.
  - Scans run one at a time.
  - Rescan joins a scan that is already running, to stay under Android's limit of 5 scans per 30 s.
- **Start screen** (`features/pi_list/pi_list_page.dart`): before Add Pi or Manage opens, the scan is stopped and further taps are ignored until the page has returned and the list has reloaded.

## Changed files
- `backend/crates/server/src/ble/{mod.rs,gatt.rs,agent.rs}` — advertising interval, zbus pairing agent
- `backend/crates/server/Cargo.toml`, `backend/Cargo.lock` — zbus `service` feature
- `backend/README.md` — advertising interval; troubleshooting for re-pairing when the Pi still has an old bond
- `frontend/lib/ble/presence_scanner.dart`, `frontend/lib/features/pi_list/{pi_list_controller.dart,pi_list_page.dart}` — presence scan and navigation guard

## How to use / test
- `cd backend && cargo fmt --check && cargo clippy --all-targets -- -D warnings`, plus `deploy/build-arm64.sh`. The agent code is Linux-only.
- `cd frontend && flutter analyze`
- Deploy: `backend/deploy/deploy.sh <user>@<host>`. The journal should show `pairing agent registered capability="NoInputNoOutput"`.
- On the phone: PI1 turns Available within a few seconds. **Manage** shows a plain "Pair?" prompt, then the PIN prompt, then the dashboard.

## Notes
- WP3 (pairing) was added during this fix, with the user's approval, after Manage failed on real hardware.
- Re-pairing while the Pi still has an old bond for the phone is rejected by BlueZ (`JustWorksRepairing = never`). Fix it with `bluetoothctl remove <phone-addr>`, or set `JustWorksRepairing = confirm`. See the README.
- Accepted: deliberately tapping Rescan repeatedly right after each short scan can still hit Android's scan limit.
- Deployed to PI1 and the app is running on the Samsung test phone. The user confirmed it works, but no step-by-step hardware checklist was run.
