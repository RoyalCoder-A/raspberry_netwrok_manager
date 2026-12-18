# Android release: Pi unreachable on the same network
**Request:** there is a bug on android production: When entering the pi detaqils page, it's saying can't reach the pi on network but they're both on the same network, but it's working find on debug. Maybe it's a permission issue
**Status:** APPROVED

## Goal
Make the Android release build reach the Pi's HTTP API on the LAN, like debug builds already do.

## Root cause
`android.permission.INTERNET` is declared only in `frontend/android/app/src/debug/AndroidManifest.xml` and `src/profile/AndroidManifest.xml` (the Flutter template adds it there for the tooling). `src/main/AndroidManifest.xml` doesn't declare it, so release builds have no INTERNET permission. Android then refuses to open any socket (EACCES). `dart:io` throws a `SocketException`, which `frontend/lib/api/pi_api_client.dart:506` maps to `PiApiErrorKind.unreachable`. The dashboard then shows "Can't reach the Pi at <ip>" (`dashboard_page.dart:321`). BLE keeps working because it doesn't need INTERNET, which explains why everything else looks fine.

Cleartext is already allowed app-wide (`android:usesCleartextTraffic="true"` in main), so that's not the cause.

## Decisions / answered questions
- Q: Runtime permission? → A: No. INTERNET is a normal install-time permission. It only has to be declared in the manifest; no `permission_handler` prompt is needed.
- Q: Add `ACCESS_NETWORK_STATE` as well? → A: Not needed for this bug. `network_info_plus` merges its own manifest entries. Not adding it keeps the change minimal.

## Approach
Declare `<uses-permission android:name="android.permission.INTERNET"/>` in the **main** manifest, with a short comment explaining why (HTTP API on the LAN, needed in release). The debug and profile manifests stay unchanged (duplicate declarations merge cleanly).

## Work packages
### WP1 — Declare INTERNET in the main manifest
- Owns files: `frontend/android/app/src/main/AndroidManifest.xml`
- Depends on: none
- Tasks: add the INTERNET `uses-permission` next to the other permissions, with a one-line comment.
- Acceptance criteria:
  - [ ] AC1.1 `src/main/AndroidManifest.xml` declares `android.permission.INTERNET` (no `maxSdkVersion`).
  - [ ] AC1.2 `flutter build apk --release` succeeds, and the merged release manifest (`build/app/intermediates/merged_manifests/release/**/AndroidManifest.xml`, or `aapt dump permissions` on the APK) contains `android.permission.INTERNET`.
  - [ ] AC1.3 `flutter analyze` passes.
  - [ ] AC1.4 No other files change.

## Out of scope
- iOS (not reported). iOS needs no INTERNET permission. A Local Network prompt (`NSLocalNetworkUsageDescription`) is a separate concern.
- Changes to error messages or the HTTP client.

## Risks / notes
- Manual check after the fix: install the release APK, open the Pi details page on the same Wi-Fi, and confirm the dashboard loads over HTTP.
- Users have to update the app. INTERNET is granted automatically on install or update, with no prompt.
