# Android release: Pi unreachable on the same network
**Date:** 2026-12-18 · **Rounds:** 1 · **Status:** Done

## What
Android release builds showed "Can't reach the Pi at <ip>" on the Pi details page, even when the phone and the Pi were on the same Wi-Fi. Debug builds worked. Release builds now reach the Pi's HTTP API too.

## How
- Root cause: `android.permission.INTERNET` was declared only in the debug and profile manifests (the Flutter template adds it there for the tooling). Without it, a release build can't open sockets. `dart:io` throws a `SocketException`, and `pi_api_client.dart:506` maps it to `unreachable`. BLE doesn't need INTERNET, so it kept working.
- Fix: declare INTERNET in the main manifest — `frontend/android/app/src/main/AndroidManifest.xml`. It's a normal install-time permission, so there's no runtime prompt.

## Changed files
- `frontend/android/app/src/main/AndroidManifest.xml` — adds the INTERNET `uses-permission` with an explanatory comment.

## How to use / test
- `cd frontend && flutter build apk --release`. Then `aapt dump permissions build/app/outputs/flutter-apk/app-release.apk` lists `android.permission.INTERNET`.
- Manual: install the release APK on a phone on the same Wi-Fi as the Pi and open the Pi details page. The dashboard should load over HTTP.

## Notes
- Verified: release build OK, `flutter analyze` clean, INTERNET present in the merged manifest and the APK. Not yet checked on a real device.
- Users get the fix by updating the app. The permission is granted automatically on update.
- iOS is unaffected and out of scope.
