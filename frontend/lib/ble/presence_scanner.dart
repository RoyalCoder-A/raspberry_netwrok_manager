import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';

/// GATT service UUID advertised by every rpi-netmgr Pi
/// (see `backend/README.md`, BLE GATT contract).
const rpiNetmgrServiceUuid = 'a31e6862-9a2c-4234-b5bc-523417029d07';

/// Why a presence scan could not run.
enum PresenceFailureReason {
  bluetoothOff,
  unsupported,
  permissionDenied,

  /// Location services are off. Android 11 and lower need them on to scan.
  locationOff,
  unknown,
}

/// Outcome of a single presence scan.
sealed class PresenceResult {
  const PresenceResult();
}

/// The scan ran; [bleIds] are the BLE remote IDs of Pis seen advertising
/// the rpi-netmgr service.
final class PresenceSeen extends PresenceResult {
  const PresenceSeen(this.bleIds);

  final Set<String> bleIds;

  @override
  String toString() => 'PresenceSeen($bleIds)';
}

/// The scan could not run (or failed while running).
final class PresenceFailure extends PresenceResult {
  const PresenceFailure(this.reason);

  final PresenceFailureReason reason;

  @override
  String toString() => 'PresenceFailure($reason)';
}

/// Finds which Pis are advertising nearby.
abstract class PresenceScanner {
  /// Scans for [timeout] and reports what was seen. Never throws.
  Future<PresenceResult> scan({Duration timeout = const Duration(seconds: 8)});
}

/// Maps a settled adapter state to a failure, or `null` if a scan should be
/// attempted. `unknown`/`turningOn` are attempted: on Android the state can
/// read `unknown` before permissions are granted, and `startScan` itself
/// requests them and reports a precise error.
@visibleForTesting
PresenceFailureReason? failureForAdapterState(BluetoothAdapterState state) {
  switch (state) {
    case BluetoothAdapterState.on:
    case BluetoothAdapterState.unknown:
    case BluetoothAdapterState.turningOn:
      return null;
    case BluetoothAdapterState.off:
    case BluetoothAdapterState.turningOff:
      return PresenceFailureReason.bluetoothOff;
    case BluetoothAdapterState.unavailable:
      return PresenceFailureReason.unsupported;
    case BluetoothAdapterState.unauthorized:
      return PresenceFailureReason.permissionDenied;
  }
}

/// Maps an error thrown by flutter_blue_plus (or its platform channels) to a
/// failure reason.
///
/// Android reports e.g. `Permission android.permission.BLUETOOTH_SCAN required
/// to scan devices` or `Bluetooth must be turned on`; Apple reports
/// `bluetooth must be turned on. (CBManagerStateUnauthorized)`.
@visibleForTesting
PresenceFailureReason reasonForScanError(Object error) {
  final String text;
  if (error is FlutterBluePlusException) {
    if (error.platform == ErrorPlatform.fbp &&
        error.code == FbpErrorCode.adapterIsOff.index) {
      return PresenceFailureReason.bluetoothOff;
    }
    text = '${error.function} ${error.description ?? ''}';
  } else if (error is PlatformException) {
    text = '${error.code} ${error.message ?? ''}';
  } else {
    return PresenceFailureReason.unknown;
  }
  final t = text.toLowerCase();
  // Android <= 11: "Location services are required for Bluetooth scan".
  if (t.contains('location services')) {
    return PresenceFailureReason.locationOff;
  }
  if (t.contains('permission') || t.contains('unauthorized')) {
    return PresenceFailureReason.permissionDenied;
  }
  if (t.contains('unsupported') || t.contains('not supported')) {
    return PresenceFailureReason.unsupported;
  }
  if (t.contains('turned on') ||
      t.contains('adapter is off') ||
      t.contains('adapter on') ||
      t.contains('poweredoff')) {
    return PresenceFailureReason.bluetoothOff;
  }
  return PresenceFailureReason.unknown;
}

/// [PresenceScanner] using flutter_blue_plus. Concurrent calls share the
/// scan already in progress instead of starting a second one.
class FlutterBluePlusPresenceScanner implements PresenceScanner {
  /// How long to wait for the adapter to leave `unknown`/`turningOn`
  /// (iOS reports `unknown` briefly after startup).
  static const _adapterSettleTimeout = Duration(seconds: 3);

  Future<PresenceResult>? _inFlight;

  @override
  Future<PresenceResult> scan({Duration timeout = const Duration(seconds: 8)}) {
    final running = _inFlight;
    if (running != null) return running;
    final future = _guardedScan(timeout);
    _inFlight = future;
    return future.whenComplete(() => _inFlight = null);
  }

  Future<PresenceResult> _guardedScan(Duration timeout) async {
    try {
      return await _scan(timeout);
    } catch (e) {
      debugPrint('PresenceScanner: scan failed: $e');
      return PresenceFailure(reasonForScanError(e));
    }
  }

  Future<PresenceResult> _scan(Duration timeout) async {
    if (!await FlutterBluePlus.isSupported) {
      return const PresenceFailure(PresenceFailureReason.unsupported);
    }

    final state = await FlutterBluePlus.adapterState
        .firstWhere(
          (s) =>
              s != BluetoothAdapterState.unknown &&
              s != BluetoothAdapterState.turningOn,
        )
        .timeout(
          _adapterSettleTimeout,
          onTimeout: () => FlutterBluePlus.adapterStateNow,
        );
    final adapterFailure = failureForAdapterState(state);
    if (adapterFailure != null) return PresenceFailure(adapterFailure);

    final seen = <String>{};
    final scanError = Completer<Object>();
    // onScanResults doesn't re-emit results from a previous scan.
    final sub = FlutterBluePlus.onScanResults.listen(
      (results) {
        for (final r in results) {
          seen.add(r.device.remoteId.str);
        }
      },
      onError: (Object e) {
        if (!scanError.isCompleted) scanError.complete(e);
      },
    );
    try {
      await FlutterBluePlus.startScan(
        withServices: [Guid(rpiNetmgrServiceUuid)],
        // Keep the plugin's default location-services check: Android <= 11
        // returns no results with location off, so it's better to fail with
        // `locationOff`. The plugin skips the check on Android 12+, where
        // `neverForLocation` means location isn't needed.
      );
      final error = await Future.any<Object?>([
        scanError.future,
        Future<Object?>.delayed(timeout),
      ]);
      if (error != null) {
        debugPrint('PresenceScanner: scan error: $error');
        return PresenceFailure(reasonForScanError(error));
      }
      return PresenceSeen(Set.unmodifiable(seen));
    } finally {
      await sub.cancel();
      await _stopQuietly();
    }
  }

  Future<void> _stopQuietly() async {
    try {
      await FlutterBluePlus.stopScan();
    } catch (e) {
      debugPrint('PresenceScanner: stopScan failed: $e');
    }
  }
}
