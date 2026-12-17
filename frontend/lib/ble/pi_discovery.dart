import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';

import 'presence_scanner.dart';

/// A Pi seen advertising the rpi-netmgr service during a discovery scan.
@immutable
class DiscoveredPi {
  const DiscoveredPi({
    required this.bleId,
    required this.name,
    required this.rssi,
  });

  /// BLE remote ID (MAC on Android, UUID on iOS).
  final String bleId;

  /// Advertised name, or `''` if the Pi didn't advertise one.
  final String name;

  /// Signal strength of the latest advertisement, in dBm.
  final int rssi;

  @override
  bool operator ==(Object other) =>
      other is DiscoveredPi &&
      other.bleId == bleId &&
      other.name == name &&
      other.rssi == rssi;

  @override
  int get hashCode => Object.hash(bleId, name, rssi);

  @override
  String toString() => 'DiscoveredPi($bleId, "$name", $rssi dBm)';
}

/// Event emitted by [PiDiscovery.scan].
sealed class DiscoveryEvent {
  const DiscoveryEvent();
}

/// All Pis seen so far in this scan, in first-seen order (unmodifiable).
final class DiscoveryUpdate extends DiscoveryEvent {
  const DiscoveryUpdate(this.pis);

  final List<DiscoveredPi> pis;

  @override
  String toString() => 'DiscoveryUpdate($pis)';
}

/// The scan could not run (or failed while running).
final class DiscoveryFailed extends DiscoveryEvent {
  const DiscoveryFailed(this.reason);

  final PresenceFailureReason reason;

  @override
  String toString() => 'DiscoveryFailed($reason)';
}

/// Discovers nearby Pis that advertise the rpi-netmgr service.
abstract class PiDiscovery {
  /// Scans for [timeout]. Emits DiscoveryUpdate on every change, then closes.
  /// On failure emits one DiscoveryFailed and closes. Never emits errors.
  /// Cancelling the subscription stops the scan.
  Stream<DiscoveryEvent> scan({Duration timeout = const Duration(seconds: 15)});

  /// Completes once every scan started so far has fully stopped (including
  /// its `stopScan`). Use it before starting another BLE scan, which a late
  /// `stopScan` would otherwise kill. Never throws.
  Future<void> idle();
}

/// One advertisement from a scan batch, reduced to what discovery needs.
@visibleForTesting
typedef ScanSighting = ({
  String bleId,
  String advName,
  String platformName,
  int rssi,
});

/// Name to show for a sighting: the advertised name, then the platform (GAP)
/// name, then `''`. Prefers `advName` because iOS may cache a stale
/// `platformName`.
@visibleForTesting
String discoveredName(String advName, String platformName) {
  final adv = advName.trim();
  if (adv.isNotEmpty) return adv;
  return platformName.trim();
}

/// Merges a scan [batch] into [current] (deduped by `bleId`, first-seen
/// order). Existing entries get the latest name and RSSI; a sighting without
/// any name keeps the name seen before (e.g. an advertisement without its
/// scan response). Returns the new unmodifiable list, or `null` if nothing
/// changed.
@visibleForTesting
List<DiscoveredPi>? mergeDiscovered(
  List<DiscoveredPi> current,
  Iterable<ScanSighting> batch,
) {
  final byId = <String, DiscoveredPi>{for (final p in current) p.bleId: p};
  var changed = false;
  for (final s in batch) {
    final previous = byId[s.bleId];
    var name = discoveredName(s.advName, s.platformName);
    if (name.isEmpty && previous != null) name = previous.name;
    final next = DiscoveredPi(bleId: s.bleId, name: name, rssi: s.rssi);
    if (next != previous) {
      // Updating an existing key keeps its insertion (first-seen) position.
      byId[s.bleId] = next;
      changed = true;
    }
  }
  return changed ? List.unmodifiable(byId.values) : null;
}

/// The flutter_blue_plus calls discovery depends on, so the scan lifecycle
/// can be tested without a platform.
@visibleForTesting
abstract class BleScanPlatform {
  Future<bool> get isSupported;
  Stream<BluetoothAdapterState> get adapterState;
  BluetoothAdapterState get adapterStateNow;

  /// Batches of sightings for the current scan only. May emit errors.
  Stream<List<ScanSighting>> get scanResults;

  /// Whether a scan is running. Emits the current value on listen.
  Stream<bool> get isScanning;

  Future<void> startScan();
  Future<void> stopScan();
}

/// [PiDiscovery] on top of a [BleScanPlatform]. Scans are serialised: a new
/// scan starts only after the previous one has fully stopped, so a late
/// `stopScan` of a cancelled scan can't kill the next one.
@visibleForTesting
class PlatformPiDiscovery implements PiDiscovery {
  PlatformPiDiscovery(
    this._platform, {
    this.adapterSettleTimeout = const Duration(seconds: 3),
  });

  final BleScanPlatform _platform;

  /// How long to wait for the adapter to leave `unknown`/`turningOn`
  /// (iOS reports `unknown` briefly after startup).
  final Duration adapterSettleTimeout;

  Future<void> _previous = Future<void>.value();

  // `_run` never throws, so `_previous` never completes with an error.
  @override
  Future<void> idle() => _previous;

  @override
  Stream<DiscoveryEvent> scan({
    Duration timeout = const Duration(seconds: 15),
  }) {
    final stop = Completer<void>();
    late final StreamController<DiscoveryEvent> controller;
    Future<void>? run;

    void requestStop() {
      if (!stop.isCompleted) stop.complete();
    }

    controller = StreamController<DiscoveryEvent>(
      onListen: () {
        final after = _previous;
        final current = _run(after, controller, stop, requestStop, timeout);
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
    StreamController<DiscoveryEvent> out,
    Completer<void> stop,
    void Function() requestStop,
    Duration timeout,
  ) async {
    void emit(DiscoveryEvent e) {
      if (!stop.isCompleted || e is DiscoveryFailed) {
        if (!out.isClosed) out.add(e);
      }
    }

    try {
      await after;
      if (stop.isCompleted) return;
      final failure = await _preflight();
      if (failure != null) {
        emit(DiscoveryFailed(failure));
        return;
      }
      if (stop.isCompleted) return;
      final scanError = await _scan(stop, requestStop, timeout, emit);
      if (scanError != null) {
        debugPrint('PiDiscovery: scan error: $scanError');
        // Shared with PresenceScanner so both report failures identically.
        // ignore: invalid_use_of_visible_for_testing_member
        emit(DiscoveryFailed(reasonForScanError(scanError)));
      }
    } catch (e) {
      debugPrint('PiDiscovery: scan failed: $e');
      // ignore: invalid_use_of_visible_for_testing_member
      emit(DiscoveryFailed(reasonForScanError(e)));
    } finally {
      requestStop();
      if (!out.isClosed) unawaited(out.close());
    }
  }

  Future<PresenceFailureReason?> _preflight() async {
    if (!await _platform.isSupported) return PresenceFailureReason.unsupported;
    final state = await _platform.adapterState
        .firstWhere(
          (s) =>
              s != BluetoothAdapterState.unknown &&
              s != BluetoothAdapterState.turningOn,
        )
        .timeout(
          adapterSettleTimeout,
          onTimeout: () => _platform.adapterStateNow,
        );
    // ignore: invalid_use_of_visible_for_testing_member
    return failureForAdapterState(state);
  }

  /// Runs the scan until [stop] completes. Returns a scan error, if any.
  Future<Object?> _scan(
    Completer<void> stop,
    void Function() requestStop,
    Duration timeout,
    void Function(DiscoveryEvent) emit,
  ) async {
    Object? scanError;
    var pis = const <DiscoveredPi>[];
    final timer = Timer(timeout, requestStop);
    final resultsSub = _platform.scanResults.listen(
      (batch) {
        if (stop.isCompleted) return;
        final merged = mergeDiscovered(pis, batch);
        if (merged == null) return;
        pis = merged;
        emit(DiscoveryUpdate(merged));
      },
      onError: (Object e) {
        scanError ??= e;
        requestStop();
      },
    );
    StreamSubscription<bool>? scanningSub;
    try {
      await _platform.startScan();
      if (!stop.isCompleted) {
        // Another scan (e.g. the start screen's presence scan) may stop ours;
        // end early instead of waiting out the timeout with no results.
        scanningSub = _platform.isScanning.listen((scanning) {
          if (!scanning) requestStop();
        });
      }
      await stop.future;
      return scanError;
    } finally {
      timer.cancel();
      await scanningSub?.cancel();
      await resultsSub.cancel();
      await _stopQuietly();
    }
  }

  Future<void> _stopQuietly() async {
    try {
      await _platform.stopScan();
    } catch (e) {
      debugPrint('PiDiscovery: stopScan failed: $e');
    }
  }
}

/// [PiDiscovery] using flutter_blue_plus, filtered by the rpi-netmgr
/// service UUID.
class FlutterBluePlusPiDiscovery implements PiDiscovery {
  final _discovery = PlatformPiDiscovery(const _FlutterBluePlusScanPlatform());

  @override
  Stream<DiscoveryEvent> scan({
    Duration timeout = const Duration(seconds: 15),
  }) => _discovery.scan(timeout: timeout);

  @override
  Future<void> idle() => _discovery.idle();
}

class _FlutterBluePlusScanPlatform implements BleScanPlatform {
  const _FlutterBluePlusScanPlatform();

  @override
  Future<bool> get isSupported => FlutterBluePlus.isSupported;

  @override
  Stream<BluetoothAdapterState> get adapterState =>
      FlutterBluePlus.adapterState;

  @override
  BluetoothAdapterState get adapterStateNow => FlutterBluePlus.adapterStateNow;

  @override
  // onScanResults doesn't re-emit results from a previous scan.
  Stream<List<ScanSighting>> get scanResults =>
      FlutterBluePlus.onScanResults.map(
        (results) => [
          for (final r in results)
            (
              bleId: r.device.remoteId.str,
              advName: r.advertisementData.advName,
              platformName: r.device.platformName,
              rssi: r.rssi,
            ),
        ],
      );

  @override
  Stream<bool> get isScanning => FlutterBluePlus.isScanning;

  @override
  Future<void> startScan() => FlutterBluePlus.startScan(
    withServices: [Guid(rpiNetmgrServiceUuid)],
    // Keep the default location-services check, like PresenceScanner.
  );

  @override
  Future<void> stopScan() => FlutterBluePlus.stopScan();
}
