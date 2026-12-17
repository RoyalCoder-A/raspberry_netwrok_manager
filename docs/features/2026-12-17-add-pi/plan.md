# Add new Pi
**Request:** Add new PI: On backend, add advertising functionality to advertise pi, and on frontend, add button should search bluetooth devices, and user select a PI and it adds to the list of PIs
**Status:** APPROVED

## Goal
Each Pi advertises a name that tells it apart from other Pis (its hostname). In the app, **Add Pi** scans for nearby rpi-netmgr Pis. The user picks one, gives it a unique name and saves it to the list on the start screen.

## Decisions / answered questions
- Q: The backend already advertises the service UUID with a fixed name `rpi-netmgr`. What should change? → A: Advertise the Pi's **hostname** by default. `BLE_DEVICE_NAME` still overrides it.
- Q: What happens after the user taps a scan result? → A: A dialog with a name field, prefilled with the advertised name. Save stores the Pi. Nothing connects to the Pi yet (no PIN, no GATT).
- Q: "Add a unique name" → A (interpretation): the saved name must be unique among saved Pis (trimmed, case-insensitive). If the advertised name is already taken, the prefill gets a suffix (`pi-garage 2`, `pi-garage 3`, …).
- Q: How do already-saved Pis appear in results? → A: Listed but disabled, marked **Added**.

## Approach
**Backend**
- New pure function in core, `device_name::advertised_name(raw_hostname: &str) -> Option<String>`:
  - Trims the input.
  - Keeps only ASCII alphanumerics, `-`, `_` and `.`.
  - Truncates to `MAX_ADV_NAME_LEN = 20` bytes so the name fits in the scan response.
  - Returns `None` if nothing is left.
- `config.rs`: the `BLE_DEVICE_NAME` default becomes `advertised_name(hostname)`, falling back to `rpi-netmgr`.
  - The hostname comes from an injected provider, so tests are deterministic. In production it reads `/proc/sys/kernel/hostname` (no shell, no external command).
  - An explicit `BLE_DEVICE_NAME` is used exactly as given (existing validation stays).
  - The resolved name is logged at startup (it already is, in `gatt.rs`).
- No changes to the GATT service or the advertisement structure. `gatt.rs` already advertises `local_name = device_name`.

**Frontend**
- `lib/ble/pi_discovery.dart` (new). It reuses `rpiNetmgrServiceUuid`, `failureForAdapterState` and `reasonForScanError` from `presence_scanner.dart`. Contract (fixed here so WP3 can rely on it):
  ```dart
  @immutable class DiscoveredPi { final String bleId; final String name; final int rssi; } // ==/hashCode on all fields
  sealed class DiscoveryEvent {}
  final class DiscoveryUpdate extends DiscoveryEvent { final List<DiscoveredPi> pis; } // all seen so far, first-seen order
  final class DiscoveryFailed extends DiscoveryEvent { final PresenceFailureReason reason; }
  abstract class PiDiscovery {
    /// Scans for [timeout]. Emits DiscoveryUpdate on every change, then closes.
    /// On failure emits one DiscoveryFailed and closes. Never emits errors.
    /// Cancelling the subscription stops the scan.
    Stream<DiscoveryEvent> scan({Duration timeout = const Duration(seconds: 15)});
  }
  class FlutterBluePlusPiDiscovery implements PiDiscovery { ... }
  ```
  - Results are filtered by the service UUID.
  - `name` is `advertisementData.advName`, then `device.platformName`, then `''`.
- `lib/features/add_pi/add_pi_controller.dart` (new). A `ChangeNotifier` that:
  - Loads saved Pis.
  - Runs a discovery, with rescan and generation guarding like `PiListController`.
  - Exposes `results`, `scanning`, `failure` and `isSaved(bleId)`.
  - Provides `suggestName(DiscoveredPi)` (unique prefill), `validateName(String) -> String?` (empty, longer than 32 or duplicate → error message) and `add(DiscoveredPi, String name) -> Future<Pi?>`.
  - `add` checks the name and `bleId` again against storage before saving. The id is generated locally (microseconds timestamp plus random hex; no new dependency).
- `add_pi_page.dart`:
  - A Keel-styled page with a "Nearby" overline, a scanning indicator, a Rescan action and the `ScannerFailureNotice` banner (reused).
  - Results use `KeelListRow` with signal strength. Saved Pis are disabled with an **Added** badge.
  - An empty state: "No Pis found" plus a hint.
  - Tapping a row opens the name dialog. Save pops the page with the new `Pi`.
- `pi_list_page.dart`: passes the repository and discovery to `AddPiPage`, and calls `_controller.load()` when a Pi was added.
- `main.dart`: creates a `FlutterBluePlusPiDiscovery`, and `App` takes it as a parameter.

## Work packages
### WP1 — Backend: hostname as advertised name
- Owns files: `backend/crates/core/src/device_name.rs` (new), `backend/crates/core/src/lib.rs`, `backend/crates/server/src/config.rs`, `backend/README.md` (only the `BLE_DEVICE_NAME` row and the advertisement/scan text in the BLE contract and checklist; keep all other existing uncommitted edits)
- Depends on: none
- Tasks: add `advertised_name` with unit tests; change the `BLE_DEVICE_NAME` default to the hostname via an injectable provider; read `/proc/sys/kernel/hostname` in production; update the docs.
- Acceptance criteria:
  - [ ] AC1.1 `advertised_name("  my-pi\n")` → `Some("my-pi")`; disallowed chars are dropped (`"pi gw!"` → `"pigw"`); the result is ≤ 20 bytes; `""` and `"!!!"` → `None`. Unit-tested.
  - [ ] AC1.2 Config with no `BLE_DEVICE_NAME` and hostname `garage-pi` → `device_name == "garage-pi"`. With an unreadable or invalid hostname → `"rpi-netmgr"`. An explicit `BLE_DEVICE_NAME` still wins. Unit-tested without touching the real hostname.
  - [ ] AC1.3 The hostname is read without spawning a process or shell.
  - [ ] AC1.4 `cargo fmt --check && cargo clippy --all-targets -- -D warnings && cargo test` pass in `backend/`.
  - [ ] AC1.5 The README documents the new default and the 20-byte limit.

### WP2 — Frontend: BLE discovery service
- Owns files: `frontend/lib/ble/pi_discovery.dart` (new), `frontend/test/ble/pi_discovery_test.dart` (new)
- Depends on: none
- Tasks: implement the `PiDiscovery` contract above with flutter_blue_plus. Put the pure logic (merging scan results into the ordered list and choosing the name) in `@visibleForTesting` functions and test them.
- Acceptance criteria:
  - [ ] AC2.1 The public API matches the contract in Approach exactly.
  - [ ] AC2.2 Pure merge function: dedupes by `bleId`, keeps first-seen order, updates name and RSSI, and falls back `advName` → `platformName` → `''`. Unit-tested.
  - [ ] AC2.3 The scan always stops (timeout, error or cancel). The stream never emits an error and always closes. Adapter-off and permission problems map to `DiscoveryFailed` with the same reasons as `PresenceScanner`.
  - [ ] AC2.4 `presence_scanner.dart` is unchanged. `flutter analyze` is clean and the new tests pass.

### WP3 — Frontend: Add Pi screen and wiring
- Owns files: `frontend/lib/features/add_pi/add_pi_page.dart`, `frontend/lib/features/add_pi/add_pi_controller.dart` (new), `frontend/lib/features/pi_list/pi_list_page.dart`, `frontend/lib/main.dart` (keep existing uncommitted edits), `frontend/test/features/fakes.dart`, `frontend/test/features/add_pi_controller_test.dart` (new), `frontend/test/features/add_pi_page_test.dart` (new), `frontend/test/features/pi_list_page_test.dart`, `frontend/test/widget_test.dart`
- Depends on: WP2 (uses its contract)
- Tasks: controller, page, name dialog, wiring and fakes (`FakePiDiscovery` driven by a `StreamController`), plus tests.
- Acceptance criteria:
  - [ ] AC3.1 Tapping **Add Pi** (FAB or the empty-state button) opens a page that starts scanning immediately and lists Pis as they arrive, showing name and signal.
  - [ ] AC3.2 Already-saved Pis (matched by `bleId`) are shown disabled with **Added**. Tapping them does nothing.
  - [ ] AC3.3 Tapping a new Pi opens a name dialog prefilled with a unique suggestion (`name`, or `name 2`/`name 3`… if taken, or `Raspberry Pi` if the advertised name is empty).
  - [ ] AC3.4 Save is blocked with an inline error for an empty name, a name over 32 chars, or a name that duplicates a saved Pi (trimmed, case-insensitive).
  - [ ] AC3.5 Save stores `Pi{id: unique, name: trimmed, bleId}` through `PiRepository.save`, pops back to the list, and the new Pi appears (list reloads and rescans). A `bleId` saved in the meantime is not saved twice.
  - [ ] AC3.6 Discovery failures show `ScannerFailureNotice`. When the scan ends with no results, an empty state and **Rescan** appear. Leaving the page cancels the scan.
  - [ ] AC3.7 `flutter analyze` is clean and `flutter test` passes (existing plus new controller and widget tests).

## Out of scope
- Connecting or pairing with the Pi, PIN entry, reading the IP (GATT client).
- Renaming or deleting saved Pis, and the Manage page.
- A unique per-Pi ID in the advertisement, and time-limited pairing mode.

## Risks / notes
- **Advertisement size:** a 128-bit UUID plus flags leaves about 8 bytes for the name in the advertising packet. BlueZ puts a longer local name in the scan response, which phones get with active scanning (the default in flutter_blue_plus). The 20-byte cap keeps it within the scan response. **Needs checking on real hardware** (nRF Connect).
- **Concurrent scans:** flutter_blue_plus runs one scan at a time. If the start screen's presence scan is still running when Add Pi opens, the discovery scan replaces it. The list rescans after returning, so this is harmless.
- **iOS caching:** iOS may cache `platformName` (GAP name). Preferring `advName` avoids showing a stale name.
- **Uncommitted work:** the working tree has uncommitted edits (deploy skill, `main.dart`, `pi_repository.dart`, `README.md`). Implementers must keep them and only add their own changes.
- Nothing will be tested against a real Pi or phone in this workflow.
