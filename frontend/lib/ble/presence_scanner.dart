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

/// An event of a presence scan.
sealed class PresenceResult {
  const PresenceResult();
}

/// The scan is running; [bleIds] are the BLE remote IDs of every Pi seen
/// advertising the rpi-netmgr service so far in this scan (cumulative).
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
  /// How long a scan runs unless it stops early. Long enough to catch a Pi
  /// whose advertisements arrive only sporadically (e.g. a Pi 3, whose Wi-Fi
  /// and Bluetooth share one radio).
  static const defaultTimeout = Duration(seconds: 15);

  /// Scans for up to [timeout].
  ///
  /// Emits a [PresenceSeen] with every Pi seen so far each time a new one is
  /// seen, then closes. Closes early once every ID in [wanted] has been seen
  /// (an empty [wanted] never ends the scan early), or if another scan stopped
  /// the shared BLE scan. On failure emits one [PresenceFailure] and closes.
  /// Never emits errors.
  ///
  /// Scans are serialised: a scan starts only after the previous one has
  /// fully stopped. Cancelling the subscription stops the scan; the cancel
  /// future completes once it has fully stopped, so another BLE scan can
  /// start safely.
  Stream<PresenceResult> scan({
    Set<String> wanted = const {},
    Duration timeout = defaultTimeout,
  });
}

/// Maps a settled adapter state to a failure, or `null` if a scan should be
/// attempted. `unknown`/`turningOn` are attempted: on Android the state can
/// read `unknown` before permissions are granted, and `startScan` itself
/// requests them and reports a precise error.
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

/// [PresenceScanner] using flutter_blue_plus, filtered by the rpi-netmgr
/// service UUID. Scans are serialised (see [PresenceScanner.scan]), so a late
/// `stopScan` of a cancelled scan can't kill the next one.
class FlutterBluePlusPresenceScanner implements PresenceScanner {
  /// How long to wait for the adapter to leave `unknown`/`turningOn`
  /// (iOS reports `unknown` briefly after startup).
  static const _adapterSettleTimeout = Duration(seconds: 3);

  // `_run` never throws, so `_previous` never completes with an error.
  Future<void> _previous = Future<void>.value();

  @override
  Stream<PresenceResult> scan({
    Set<String> wanted = const {},
    Duration timeout = PresenceScanner.defaultTimeout,
  }) {
    final want = Set<String>.unmodifiable(wanted);
    final stop = Completer<void>();
    late final StreamController<PresenceResult> controller;
    Future<void>? run;

    void requestStop() {
      if (!stop.isCompleted) stop.complete();
    }

    controller = StreamController<PresenceResult>(
      onListen: () {
        final current = _run(
          _previous,
          controller,
          stop,
          requestStop,
          want,
          timeout,
        );
        run = current;
        _previous = current;
      },
      onCancel: () {
        requestStop();
        return run;
      },
    );
    return controller.stream;
  }

  Future<void> _run(
    Future<void> after,
    StreamController<PresenceResult> out,
    Completer<void> stop,
    void Function() requestStop,
    Set<String> wanted,
    Duration timeout,
  ) async {
    void emit(PresenceResult r) {
      if (!stop.isCompleted || r is PresenceFailure) {
        if (!out.isClosed) out.add(r);
      }
    }

    try {
      await after;
      if (stop.isCompleted) return;
      final failure = await _preflight();
      if (failure != null) {
        emit(PresenceFailure(failure));
        return;
      }
      if (stop.isCompleted) return;
      final scanError = await _scan(stop, requestStop, wanted, timeout, emit);
      if (scanError != null) {
        debugPrint('PresenceScanner: scan error: $scanError');
        emit(PresenceFailure(reasonForScanError(scanError)));
      }
    } catch (e) {
      debugPrint('PresenceScanner: scan failed: $e');
      emit(PresenceFailure(reasonForScanError(e)));
    } finally {
      requestStop();
      if (!out.isClosed) unawaited(out.close());
    }
  }

  Future<PresenceFailureReason?> _preflight() async {
    if (!await FlutterBluePlus.isSupported) {
      return PresenceFailureReason.unsupported;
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
    return failureForAdapterState(state);
  }

  /// Runs the scan until [stop] completes. Returns a scan error, if any.
  Future<Object?> _scan(
    Completer<void> stop,
    void Function() requestStop,
    Set<String> wanted,
    Duration timeout,
    void Function(PresenceResult) emit,
  ) async {
    Object? scanError;
    final seen = <String>{};
    final timer = Timer(timeout, requestStop);
    // onScanResults doesn't re-emit results from a previous scan.
    final resultsSub = FlutterBluePlus.onScanResults.listen(
      (results) {
        if (stop.isCompleted) return;
        var added = false;
        for (final r in results) {
          if (seen.add(r.device.remoteId.str)) added = true;
        }
        if (!added) return;
        emit(PresenceSeen(Set.unmodifiable(seen)));
        if (wanted.isNotEmpty && seen.containsAll(wanted)) requestStop();
      },
      onError: (Object e) {
        scanError ??= e;
        requestStop();
      },
    );
    StreamSubscription<bool>? scanningSub;
    var stoppedElsewhere = false;
    try {
      await FlutterBluePlus.startScan(
        withServices: [Guid(rpiNetmgrServiceUuid)],
        // Keep the plugin's default location-services check: Android <= 11
        // returns no results with location off, so it's better to fail with
        // `locationOff`. The plugin skips the check on Android 12+, where
        // `neverForLocation` means location isn't needed.
      );
      if (!stop.isCompleted) {
        // Another scan (e.g. Add Pi's discovery) may replace ours. End right
        // away instead of waiting out the timeout with no results, and don't
        // call `stopScan`, which would kill that other scan.
        scanningSub = FlutterBluePlus.isScanning.listen((scanning) {
          if (!scanning && !stop.isCompleted) {
            stoppedElsewhere = true;
            requestStop();
          }
        });
      }
      await stop.future;
      return scanError;
    } finally {
      timer.cancel();
      await scanningSub?.cancel();
      await resultsSub.cancel();
      if (!stoppedElsewhere) await _stopQuietly();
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
