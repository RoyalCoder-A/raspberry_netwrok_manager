# Reliable Pi presence detection
**Request:** "on the main page, it's saying PI1 is not in range, but on the add page, it can find it and is saying it's added!"
**Status:** APPROVED

## Goal
The start screen shows a nearby Pi as **Available** reliably, even on a Pi 3 whose Wi-Fi and Bluetooth share one radio.

## Decisions / answered questions
- Q: Cause? → A: The phone logs show that matching works (the same BLE address on both pages). PI1's advertisements arrive only sporadically: two 8 s presence scans saw none, and the Add page saw them 1–4 s apart. On the Pi 3B (Wi-Fi only, shared radio) with BlueZ's default ~1.28 s advertising interval, several advertisements in a row get lost.
- Q: Fix both sides? → A: Yes (user approved).

## Approach
- **Backend:** set the advertisement's `min_interval`/`max_interval` (bluer `Advertisement`) to 100 ms / 150 ms, defined as named constants.
- **App:**
  - `PresenceScanner` reports sightings as they arrive (streaming).
  - `PiListController` marks a Pi available on its first sighting during the scan.
  - The scan stops early once every saved Pi has been seen.
  - Timeout goes from 8 s to 15 s.
  - A scan failure still reports its failure reason.
- **No tests** (project rule).

## Work packages
### WP1: Faster BLE advertising
- Owns files: `backend/crates/server/src/ble/gatt.rs`, `backend/crates/server/src/ble/mod.rs`, `backend/README.md`
- Depends on: none
- Acceptance criteria:
  - [ ] AC1.1 The advertisement sets `min_interval` = 100 ms and `max_interval` = 150 ms via named constants with a comment explaining why (Pi 3 shared radio).
  - [ ] AC1.2 The README mentions the advertising interval.
  - [ ] AC1.3 `cargo fmt --check` and `clippy -D warnings` pass on macOS, and the Linux arm64 clippy/build passes.

### WP2: Presence scan reports Pis as soon as seen
- Owns files: `frontend/lib/ble/presence_scanner.dart`, `frontend/lib/features/pi_list/pi_list_controller.dart`, `frontend/lib/features/pi_list/pi_list_page.dart` (only if needed)
- Depends on: none
- Acceptance criteria:
  - [ ] AC2.1 During a scan, a saved Pi switches from Scanning to Available on its first sighting, without waiting for the scan to end.
  - [ ] AC2.2 The scan stops early once every saved Pi has been seen; otherwise it runs for 15 s.
  - [ ] AC2.3 Pis seen in the newest scan stay Available after it ends. Scans replaced by a newer rescan are still ignored. Failures still show the same notices.
  - [ ] AC2.4 The scan is always stopped (also on dispose or replacement), so the Add Pi and dashboard flows (`discovery.idle()` / BLE connect) are unaffected.
  - [ ] AC2.5 `flutter analyze` is clean.

### WP3: Pairing agent accepts Just Works pairing
- Added after the user hit "Bluetooth error" on Manage (user approved). The phone log showed BOND_BONDING → BOND_NONE within 12 ms. The Pi's agent (`ble/agent.rs`) is registered with no handlers, and bluer answers **Rejected** for any unset handler. So BlueZ's RequestAuthorization / RequestConfirmation for the incoming Just Works pairing is rejected.
- Owns files: `backend/crates/server/src/ble/agent.rs`, `backend/crates/server/Cargo.toml`, `backend/Cargo.lock`
- Depends on: none (WP1 is done; WP3 doesn't touch WP1's files)
- Design (decided after a WP3 blocker): bluer 0.17's `Agent` switches the capability to `DisplayYesNo` as soon as any handler is set, which would make the phone show a 6-digit code. So `agent.rs` implements its own `org.bluez.Agent1` over zbus (zbus `service` feature added), registered as `NoInputNoOutput` + default agent:
  - RequestAuthorization and RequestConfirmation accept.
  - PIN, passkey and service-authorization requests are rejected.
  - The agent is unregistered on drop.
  - `register()` keeps a compatible signature for `gatt.rs`.
- Acceptance criteria:
  - [ ] AC3.1 `request_authorization` and `request_confirmation` accept (Ok) and log the device address at info level, never any secret. The other handlers (PIN code, passkey, service authorization) stay unset.
  - [ ] AC3.2 The agent capability stays compatible with Just Works (the phone shows at most a plain "Pair?" prompt, no passkey). The code comment explains that the app PIN, not pairing, gates access.
  - [ ] AC3.3 `cargo fmt --check`, `clippy -D warnings` on macOS, and Linux arm64 clippy and build pass.

## Out of scope
- Changing the Add Pi scan, or the BLE connection on the dashboard.

## Risks / notes
- A shorter advertising interval uses a little more radio time on the Pi; 100–150 ms is a common value for connectable devices.
- Needs a real check on the phone and the Pi after the redeploy.
