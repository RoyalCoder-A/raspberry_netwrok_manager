# raspberry_network_manager

Flutter app (Android + iOS) to find, add and manage Raspberry Pis running the
`rpi-netmgr` backend.

```sh
flutter analyze
flutter run
```

## Platform notes

### Android
- **Cleartext HTTP:** the Pi's API is plain HTTP on a LAN IP. LAN IPs can't be
  listed in a network security config, so `android:usesCleartextTraffic="true"`
  is set on `<application>`. The API token travels unencrypted on the local
  network (accepted risk, see `backend/README.md`).
- **Location:** Android 10+ only reveals the phone's Wi-Fi SSID to apps with
  `ACCESS_FINE_LOCATION` granted and Location turned on. The app asks for it
  only when the network picker opens. If it's denied, the "Use phone's
  network" shortcut is hidden. The BLE scan permission keeps `neverForLocation`.

### iOS
- `NSAllowsLocalNetworking` (ATS), `NSLocalNetworkUsageDescription` and
  `NSLocationWhenInUseUsageDescription` are set in `ios/Runner/Info.plist`.
- `permission_handler` is resolved through Swift Package Manager here, which
  enables the location permission automatically because
  `NSLocationWhenInUseUsageDescription` is in `Info.plist`. If you switch the
  project to CocoaPods, add `'PERMISSION_LOCATION_WHENINUSE=1'` to
  `GCC_PREPROCESSOR_DEFINITIONS` in the Podfile's `post_install` block.
- **Access WiFi Information entitlement (not added).** iOS only returns the
  current SSID to apps with the `com.apple.developer.networking.wifi-info`
  entitlement, which needs a paid Apple Developer team (not a Personal Team).
  Without it, the SSID is `null` and the "Use phone's network" shortcut is
  hidden; everything else works. To enable it: open `ios/Runner.xcworkspace`
  in Xcode → Runner target → *Signing & Capabilities* → *+ Capability* →
  **Access WiFi Information**. This creates `Runner.entitlements` and enables
  the capability on the App ID.
