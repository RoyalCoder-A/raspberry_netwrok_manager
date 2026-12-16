# Start screen (PI list)
**Date:** 2026-12-16 · **Rounds:** 2 · **Status:** Done

## What
The app now opens on a "Pis" screen styled with the Keel design system from `design/`. It lists each saved Pi by name with a status: Available, Not in range, or Scanning. Available Pis have a **Manage** button, and there's an **Add Pi** button (a square floating button, or a large button when the list is empty). Both open "Coming soon" placeholder pages. A Pi counts as available when a short Bluetooth scan sees it advertising the rpi-netmgr service.

## How
- **Keel design system** (`frontend/lib/design_system/`):
  - Every design token as a Dart constant.
  - Light and dark themes that follow the system setting.
  - A `KeelPalette` theme extension for status and line colours.
  - Shared widgets: status dot, status word and badge (`KeelStatus`/`KeelBadge`), banner (`KeelNotice`), list row and list (`KeelListRow`/`KeelList`) and section label (`KeelOverline`).
  - The design's WOFF2 fonts converted to TTF in `frontend/assets/fonts/`.
- **Storage:** saved Pis (`{id, name, bleId}`) are kept on the device by `SharedPrefsPiRepository` (`frontend/lib/data/pi_repository.dart`). Corrupt data loads as an empty list. Debug builds add three sample Pis when storage is empty.
- **Presence:** `FlutterBluePlusPresenceScanner` (`frontend/lib/ble/presence_scanner.dart`) runs an 8 s scan filtered by service UUID and always stops it. It never throws. Bluetooth off, unsupported, no permission, location off (Android 11 and older) and unknown errors come back as failures.
- **Start screen** (`frontend/lib/features/pi_list/`):
  - `PiListController` (a `ChangeNotifier`) ignores results from an older scan once a newer one has started.
  - A large app bar that collapses and gains `shadow-sm`, plus Rescan and pull-to-refresh.
  - A warning banner when Bluetooth is unusable.
- **Placeholder pages:** `frontend/lib/features/manage_pi/` and `frontend/lib/features/add_pi/`.

## Changed files
- `frontend/pubspec.yaml`, `frontend/pubspec.lock` — `shared_preferences`, `flutter_blue_plus`, the font list and a test-only `shared_preferences_platform_interface`
- `frontend/android/app/src/main/AndroidManifest.xml`, `frontend/ios/Runner/Info.plist` — Bluetooth permissions and usage text
- `frontend/assets/fonts/*.ttf` — Chakra Petch, IBM Plex Sans and IBM Plex Mono
- `frontend/lib/design_system/**` — tokens, themes and shared widgets
- `frontend/lib/models/pi.dart`, `frontend/lib/data/pi_repository.dart`, `frontend/lib/ble/presence_scanner.dart` — data and Bluetooth layer
- `frontend/lib/features/**`, `frontend/lib/main.dart` — screens and app setup
- `frontend/test/**` — 106 tests (design system, model, storage, scanner, controller, screens, app startup)

## How to use / test
- `cd frontend && flutter analyze && flutter test` (106 pass)
- `flutter run` on a real phone. Debug builds show three sample Pis, which show "Not in range" because their Bluetooth IDs are made up. Pull down or tap Rescan to scan again.

## Notes
- **Not verified:** `flutter build apk --debug` (no Android SDK on the dev machine), and scanning against a real Pi on a real device.
- **Bluetooth ID matching:** a Pi is matched by its Bluetooth device ID (`bleId`), not by name. On iOS that ID is different on each phone. The future Add Pi flow has to save it.
- **Icons:** Flutter's built-in sharp Material icons, close to the design's Material Symbols Sharp but not identical.
- **Page transitions on iOS:** iOS keeps its default transition so swipe-back still works.
- **Large app bar:** lives in `features/pi_list/`; it could move into the design system later.
- **First scan:** the first automatic scan is skipped when no Pis are saved, so the permission prompt doesn't appear before there's anything to look for.
- **`flutter_blue_plus` licence:** free for personal and nonprofit use, but commercial use needs a paid licence.
- **Deferred:** the real Add Pi and Manage pages, and the bottom tab bar.
