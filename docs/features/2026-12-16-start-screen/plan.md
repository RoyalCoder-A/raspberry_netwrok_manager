# Start screen (PI list)
**Request:** Start screen of the app, the design system should be on designs directory. The starting page should show all our PIs, by their name and if they're available or not. Each available one will have a manage button that redirects to manage PI page which is not implemented yet. Also an add pi button should be on the main page that is not implemented yet either
**Status:** APPROVED

## Goal
Replace the Flutter counter scaffold with a start screen styled with the **Keel** design system (`design/`). It lists saved PIs by name with an Available / Unavailable status (based on BLE presence), shows a Manage button on each available PI, and has an Add Pi button. Manage and Add Pi open placeholder pages.

## Decisions / answered questions
- Q: Design system source? → A: `design/` (Keel). The tokens are in `design/tokens/keel-tokens.json`/`.css`, the component rules in `design/components/*/README.md`, and the screen mockups in `design/components/Screens/preview.html`.
- Q: Where do PIs come from? → A: On-device storage (`shared_preferences`). The list starts empty and shows an empty state. A seed that only runs in debug builds lets us test until Add Pi exists.
- Q: How is "available" decided? → A: BLE presence. The PI is advertising the rpi-netmgr service UUID `a31e6862-9a2c-4234-b5bc-523417029d07` nearby.
- Q: Manage / Add Pi? → A: Placeholder "Coming soon" pages. `ManagePiPage` receives the selected `Pi`.
- Q: State management? → A: Minimal. `ChangeNotifier` + `Navigator`, repositories injected through constructors. New deps: `shared_preferences` and `flutter_blue_plus` only.
- Lead decision: a saved PI is matched to scan results by its **BLE remote ID** (`bleId`), not by the local name, because every Pi defaults to `rpi-netmgr`. Add Pi will capture the ID later.
- Lead decision: presence uses a short scan (~8 s, filtered by service UUID) when the screen opens, on pull-to-refresh and from the app-bar Rescan button. A PI is available if it was seen in the latest scan. There is no continuous scanning.
- Lead decision (fonts): Flutter on Android and iOS can't load WOFF2. The `design/fonts/*.woff2` files are converted to TTF with fontTools in a scratch venv, not a project dependency, and bundled under `frontend/assets/fonts/`. IBM Plex Sans (variable) is turned into fixed 400 and 600 weights. Family names: `Chakra Petch`, `IBM Plex Sans`, `IBM Plex Mono`. All are OFL, so redistributing them is allowed.
- Lead decision (icons): use Flutter's built-in Material **Sharp** icons (`Icons.*_sharp`) instead of adding a Material Symbols package. The look is close and needs no new dependency.
- Lead decision (theme mode): light and dark Keel themes, following the system setting (`ThemeMode.system`).

## Approach
```
frontend/
  assets/fonts/*.ttf                          (WP1) converted Keel fonts
  lib/
    main.dart                                 (WP3) MaterialApp: KeelTheme.light/dark, DI, home = PiListPage
    design_system/                            (WP1)
      tokens.dart       KeelColors (light/dark), KeelSpace, KeelRadius, KeelSize, KeelMotion, KeelFonts, KeelText styles
      keel_theme.dart   ThemeData light/dark + ThemeExtension<KeelPalette> (status colours, line, surface-2, ink-muted…)
      widgets/status.dart   KeelStatus (8px dot + word), KeelBadge; tone: success|warning|danger|signal|neutral
      widgets/notice.dart   KeelNotice (full-width soft banner: icon, bold title, body)
      widgets/list_row.dart KeelListRow (lead 40×40 tile + corner status dot, title, subtitle, one trailing), KeelOverline
    models/pi.dart                            (WP2)
    data/pi_repository.dart                   (WP2)
    ble/presence_scanner.dart                 (WP2)
    features/pi_list/{pi_list_controller,pi_list_page}.dart  (WP3)
    features/manage_pi/manage_pi_page.dart    (WP3) placeholder
    features/add_pi/add_pi_page.dart          (WP3) placeholder
```
**Start screen layout (following Keel):**
- **Large top app bar** (`is-large`) titled "Pis" with a trailing Rescan icon button (`refresh`). It's 56 px high, has a 1 px `line` bottom edge, and the title uses the `display` style.
- `KeelOverline` "Saved · N", then a full-bleed list with one `KeelListRow` per PI:
  - Lead tile: `dns` icon with a status dot at its corner.
  - Title: the PI name (`body-lg`).
  - Subtitle: `KeelStatus` with a word, so status never relies on colour alone.
    - **Available** = `success`.
    - **Not in range** = `danger`.
    - **Scanning** = `signal`, while a scan is running and the PI hasn't been seen yet.
  - Trailing (one element only): a small tonal **Manage** button (32 px, square corners) on available rows. Unavailable rows have no trailing element.
- **Add Pi:**
  - When there are saved PIs, a square FAB (`add` icon, tooltip and semantics label "Add Pi", `shadow-md`).
  - When there are none, the FAB is hidden. The empty state shows a short message and a large primary **Add Pi** button, so there's only one primary action on screen.
- **Bluetooth unusable** (off, unsupported or no permission): a `KeelNotice` (warning tone) at the top with "state the fact, then the fix" copy, e.g. "Bluetooth is off. Turn it on to see which Pis are nearby." All PIs then show "Not in range".
- **Placeholder pages:** a default `TopAppBar` with a back button and title ("Manage" + PI name / "Add Pi"), and centred "Coming soon" body text.

## Work packages
### WP1 — Keel design system (theme, fonts, base widgets)
- Owns files: `frontend/assets/fonts/*` (new), `frontend/lib/design_system/**` (new), `frontend/test/design_system/**` (new)
- Depends on: none
- Tasks:
  - Convert the fonts. Use a scratch venv with `fonttools[woff]` and `brotli` to turn the WOFF2 files into TTF: `ChakraPetch-Medium.ttf` (500), `ChakraPetch-SemiBold.ttf` (600), `IBMPlexSans-Regular.ttf` (400), `IBMPlexSans-SemiBold.ttf` (600, made from the variable font), `IBMPlexMono-Regular.ttf` (400) and `IBMPlexMono-Medium.ttf` (500). Don't add a pubspec entry: WP2 declares these exact paths.
  - Port every token from `design/tokens/keel-tokens.json` to Dart constants.
  - Build the light and dark `ThemeData` from them:
    - The colour scheme maps primary, on-primary, surface, error=danger and so on.
    - The text theme uses the Keel type scale.
    - Shapes are 2 px (`radius-xs`), and buttons are 44 px tall (32 for small, 52 for large).
    - The FAB is square with `shadow-md`, the app bar is a `surface` bar with a `line` bottom edge and no tint, the divider is `line`, and the focus colour is `focus`.
    - Page transitions use 200 ms with the `ease-sharp` curve.
  - Add a `ThemeExtension` for status colours and the other tokens Material has no slot for.
  - Add the base widgets listed above.
- Acceptance criteria:
  - [ ] AC1.1 Every colour (light and dark), space, radius, size, motion and type-style token in `keel-tokens.json` has a Dart constant with the same value.
  - [ ] AC1.2 `KeelTheme.light` and `KeelTheme.dark` exist. Both carry the `KeelPalette` extension, which has success, warning, danger, signal (plus their `-soft` variants), line, line-strong, surface-2 and ink-muted.
  - [ ] AC1.3 Corners are at most 4 px everywhere, and only status dots are round. Buttons are square-cornered at 2 px. The FAB is square.
  - [ ] AC1.4 The six TTF files exist and are valid fonts (`fc-scan` or fontTools opens them).
  - [ ] AC1.5 Widget tests: `KeelStatus` renders its word and the dot in the tone's colour for each tone. `KeelListRow` renders the title, subtitle and trailing widget. `KeelNotice` renders the title and body.
  - [ ] AC1.6 `flutter analyze` is clean, and the WP1 tests pass.

### WP2 — Data + BLE presence layer + project config
- Owns files: `frontend/pubspec.yaml`, `frontend/pubspec.lock`, `frontend/lib/models/pi.dart`, `frontend/lib/data/pi_repository.dart`, `frontend/lib/ble/presence_scanner.dart`, `frontend/android/app/src/main/AndroidManifest.xml`, `frontend/android/app/build.gradle*` (minSdk only, if required), `frontend/ios/Runner/Info.plist`, `frontend/test/models/**`, `frontend/test/data/**`, `frontend/test/ble/**`
- Depends on: none
- Tasks:
  - `flutter pub add shared_preferences flutter_blue_plus`. Add the `flutter: fonts:` block for the 3 families and 6 asset paths from WP1, with the exact names and weights given there.
  - Add the `Pi` model `{id, name, bleId}` with JSON.
  - Add `PiRepository` (abstract) and `SharedPrefsPiRepository` with `loadAll`, `save` and `remove`. Malformed stored data returns `[]` and doesn't throw. Add a `seedIfEmptyForDebug()` that does nothing unless `kDebugMode` is set.
  - Add `PresenceScanner` (abstract) and `FlutterBluePlusPresenceScanner`. `Future<PresenceResult> scan({Duration timeout = 8s})` returns either `seen: Set<String> bleIds` or a failure (`bluetoothOff`, `unsupported`, `permissionDenied`). It filters by the service UUID, always stops scanning, and turns plugin exceptions into failures.
  - Platform setup:
    - Android: `BLUETOOTH_SCAN` with `neverForLocation`, plus `BLUETOOTH_CONNECT`. Legacy `BLUETOOTH`, `BLUETOOTH_ADMIN` and `ACCESS_FINE_LOCATION` with `maxSdkVersion`. Raise minSdk only if the plugin needs it.
    - iOS: `NSBluetoothAlwaysUsageDescription`.
- Acceptance criteria:
  - [ ] AC2.1 `Pi` JSON round-trips. If the stored JSON is malformed, `loadAll` returns `[]`.
  - [ ] AC2.2 Repository unit tests (using `SharedPreferences.setMockInitialValues`) pass for load, save (insert and update by id) and remove.
  - [ ] AC2.3 The scanner uses service UUID `a31e6862-9a2c-4234-b5bc-523417029d07`, stops scanning after the timeout or on error, and never throws to callers. The mapping from errors to failures is unit-tested through an injectable seam or a pure function.
  - [ ] AC2.4 The pubspec font block matches WP1's file names. The Android and iOS Bluetooth permissions and usage strings are present. `flutter build apk --debug` succeeds if the Android toolchain is available; otherwise report that it was skipped.

### WP3 — Start screen UI + placeholders
- Owns files: `frontend/lib/main.dart`, `frontend/lib/features/**` (new), `frontend/test/widget_test.dart` (replaced), `frontend/test/features/**` (new)
- Depends on: WP1, WP2
- Tasks:
  - Build `PiListController` (ChangeNotifier). It loads PIs, runs a scan, and exposes the status of each PI and any scanner failure. Results from a scan that a newer one has replaced are ignored. It doesn't call `notifyListeners` after `dispose`.
  - Build `PiListPage`, laid out as described in Approach, using only WP1 widgets and theme.
  - Wire `main.dart` to `KeelTheme.light`/`dark` with `ThemeMode.system`, and inject the real repository and scanner. Call the debug seed.
  - Build the two placeholder pages.
  - Remove the counter scaffold.
- Acceptance criteria:
  - [ ] AC3.1 Widget test (fake repo + fake scanner): every saved PI's name is shown. Seen PIs show "Available", unseen show "Not in range", and "Scanning" shows while a scan is pending.
  - [ ] AC3.2 Manage appears only on available rows. Tapping it opens `ManagePiPage` with that PI's name.
  - [ ] AC3.3 With saved PIs, the FAB "Add Pi" opens `AddPiPage`. With none, the empty state's "Add Pi" button opens it and no FAB is shown.
  - [ ] AC3.4 A scanner failure shows a `KeelNotice` with the matching message, and every PI shows "Not in range".
  - [ ] AC3.5 Pull-to-refresh and the app-bar Rescan button each start a new scan.
  - [ ] AC3.6 No hard-coded colours, sizes or font families in `features/**`; they all come from the theme or `design_system`. `flutter analyze` and `flutter test` are clean.

WP1 and WP2 run in parallel. WP3 runs after both.

## Out of scope
- The real Add Pi flow (BLE pairing, PIN, saving `bleId`/IP) and the real Manage Pi page.
- HTTP reachability checks, background scanning, bottom tab bar, and backend changes.

## Risks / notes
- On iOS the BLE remote ID is different on each phone and can change after the system resets Bluetooth. This is acceptable for now.
- BLE can't be tested in CI or the simulator. Presence is checked through fakes only. A device test is manual.
- The app uses the `material_ui` package (decoupled Material in Flutter 3.50), so imports must come from `package:material_ui/material_ui.dart`.
- The built-in Sharp Material Icons are close to Material Symbols Sharp but not identical.
