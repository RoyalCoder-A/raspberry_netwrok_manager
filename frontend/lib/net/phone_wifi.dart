import 'package:flutter/foundation.dart';
import 'package:network_info_plus/network_info_plus.dart';
import 'package:permission_handler/permission_handler.dart';

/// The Wi-Fi network the phone is currently on.
abstract class PhoneWifi {
  /// The phone's current SSID, or null when unknown (no Wi-Fi, permission
  /// denied, missing iOS entitlement, or any error). Never throws.
  ///
  /// May ask for the location permission, so call it only when the network
  /// picker opens.
  Future<String?> currentSsid();
}

/// Normalizes a raw SSID from the platform.
///
/// Android wraps the name in double quotes and reports `<unknown ssid>` when
/// it can't read it. Returns null for null, empty or unknown values.
String? normalizeSsid(String? raw) {
  if (raw == null) return null;
  var ssid = raw;
  if (ssid.length >= 2 && ssid.startsWith('"') && ssid.endsWith('"')) {
    ssid = ssid.substring(1, ssid.length - 1);
  }
  if (ssid.isEmpty || ssid == '<unknown ssid>') return null;
  return ssid;
}

/// [PhoneWifi] on network_info_plus, asking for location-when-in-use first.
///
/// iOS also needs the "Access WiFi Information" entitlement; without it the
/// plugin returns null (see README).
class PlatformPhoneWifi implements PhoneWifi {
  final _networkInfo = NetworkInfo();

  static Future<bool> _requestLocation() async {
    final status = await Permission.locationWhenInUse.request();
    return status.isGranted || status.isLimited;
  }

  @override
  Future<String?> currentSsid() async {
    try {
      if (!await _requestLocation()) return null;
      return normalizeSsid(await _networkInfo.getWifiName());
    } catch (e) {
      debugPrint('PhoneWifi: failed to read SSID: $e');
      return null;
    }
  }
}
