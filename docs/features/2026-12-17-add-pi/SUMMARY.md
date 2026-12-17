# Add new Pi
**Date:** 2026-12-17 · **Rounds:** 3 · **Status:** Done

## What
Each Pi now advertises its hostname over Bluetooth instead of the shared name `rpi-netmgr`, so you can tell Pis apart. In the app, **Add Pi** scans for nearby rpi-netmgr Pis and lists them live with signal strength. Pis you have already saved are greyed out and marked **Added**. Tap a Pi, give it a name (prefilled, and it must be unique among your saved Pis), and it appears in the list on the start screen.

## How
- **Advertised name:**
  - `advertised_name` (`backend/crates/core/src/device_name.rs`) cleans up the hostname: it trims it, keeps only ASCII letters, digits, `-`, `_` and `.`, and caps it at 20 bytes.
  - `BLE_DEVICE_NAME` now defaults to that name, falling back to `rpi-netmgr` (`backend/crates/server/src/config.rs`).
  - The hostname is read from `/proc/sys/kernel/hostname`, without starting a process.
- **Discovery:** `PiDiscovery` and `FlutterBluePlusPiDiscovery` (`frontend/lib/ble/pi_discovery.dart`):
  - a 15 s scan filtered by the service UUID that sends the live list of Pis found;
  - always stops the scan and never throws;
  - runs scans one at a time;
  - `idle()` completes once every scan has fully stopped.
- **Add Pi screen:** `AddPiController` and `AddPiPage` (`frontend/lib/features/add_pi/`):
  - name suggestion and checks (not empty, at most 32 characters, unique ignoring case);
  - before saving, `add()` re-reads storage and checks the name and Bluetooth ID again, so the same Pi is never saved twice;
  - restarts the scan once if something else stops it early.
- **Hand-off to the list:** the start screen waits for `discovery.idle()` and then always reloads and rescans when Add Pi closes. This way the Add Pi scan can't stop the start screen's availability scan.

## Changed files
- `backend/crates/core/src/{device_name.rs,lib.rs}` — name cleanup and its tests
- `backend/crates/server/src/config.rs` — hostname default, with the hostname source injectable for tests
- `backend/README.md` — new `BLE_DEVICE_NAME` default and the 20-byte limit
- `frontend/lib/ble/pi_discovery.dart` — Bluetooth discovery service
- `frontend/lib/features/add_pi/{add_pi_controller.dart,add_pi_page.dart}` — Add Pi screen and name dialog
- `frontend/lib/features/pi_list/pi_list_page.dart`, `frontend/lib/main.dart` — wiring
- `frontend/test/**` — discovery, controller, page and list tests (165 frontend tests in total)

## How to use / test
- `cd backend && cargo fmt --check && cargo clippy --all-targets -- -D warnings && cargo test` (32 core + 28 server tests)
- `cd frontend && flutter analyze && flutter test` (165 tests)
- On a device: tap **Add Pi**, wait for the Pi (shown by its hostname), tap it, confirm the name, and tap **Save**.

## Notes
- **Not verified on hardware:**
  - The name has to fit in the Bluetooth scan response packet. Check with nRF Connect that a Pi with a long hostname shows its full name.
  - Nothing was tested against a real Pi or phone.
- **Changes from the plan:**
  - `PiDiscovery` gained `idle()` (fix for V1).
  - The list reloads after every return from Add Pi, not only after an add (V2/R2).
  - The scan restarts once if something else stops it early.
  - Pull-to-refresh on Add Pi.
  - A "Couldn't save" error in the dialog.
- `add_pi_page.dart` imports `ScannerFailureNotice` from `pi_list_page.dart`, so each file imports the other. It could move to a shared file later.
- `pi_discovery.dart` calls two `@visibleForTesting` helpers from `presence_scanner.dart`, with `// ignore:` comments. Removing the annotation there would be cleaner.
- **Follow-up (deploy):** the first-install env file used to set `BLE_DEVICE_NAME=rpi-netmgr`, which overrode the hostname default. `backend/deploy/pi-install.sh` now leaves it commented out (`HELPER_VERSION` 3, so the next deploy asks for the one-time bootstrap again). Pis installed earlier have to delete that line from `/etc/rpi-netmgr.env` by hand, then restart `rpi-netmgr`.
- Out of scope: pairing and PIN entry, renaming or deleting Pis, a unique Pi ID in the advertisement.
