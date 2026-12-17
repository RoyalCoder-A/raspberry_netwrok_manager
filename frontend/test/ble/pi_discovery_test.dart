import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:raspberry_network_manager/ble/pi_discovery.dart';
import 'package:raspberry_network_manager/ble/presence_scanner.dart';

ScanSighting sighting(
  String bleId, {
  String advName = '',
  String platformName = '',
  int rssi = -60,
}) => (bleId: bleId, advName: advName, platformName: platformName, rssi: rssi);

class FakeScanPlatform implements BleScanPlatform {
  FakeScanPlatform({
    this.supported = true,
    this.state = BluetoothAdapterState.on,
    this.startError,
  });

  bool supported;
  BluetoothAdapterState state;
  Object? startError;

  final results = StreamController<List<ScanSighting>>.broadcast();
  final scanning = StreamController<bool>.broadcast();
  int startCalls = 0;
  int stopCalls = 0;
  bool scanningNow = false;

  /// When set, stopScan doesn't finish until it completes.
  Completer<void>? stopGate;

  /// Order of start/stop calls, for serialisation checks.
  final calls = <String>[];

  @override
  Future<bool> get isSupported async => supported;

  @override
  Stream<BluetoothAdapterState> get adapterState => Stream.value(state);

  @override
  BluetoothAdapterState get adapterStateNow => state;

  @override
  Stream<List<ScanSighting>> get scanResults => results.stream;

  @override
  Stream<bool> get isScanning async* {
    yield scanningNow;
    yield* scanning.stream;
  }

  @override
  Future<void> startScan() async {
    startCalls++;
    calls.add('start');
    final error = startError;
    if (error != null) throw error;
    scanningNow = true;
  }

  @override
  Future<void> stopScan() async {
    stopCalls++;
    calls.add('stop');
    await stopGate?.future;
    scanningNow = false;
  }

  /// Stops the scan from outside (e.g. another scanner).
  void stopExternally() {
    scanningNow = false;
    scanning.add(false);
  }
}

/// Lets pending microtasks and zero-length timers run.
Future<void> pump() => Future<void>.delayed(Duration.zero);

void main() {
  group('DiscoveredPi', () {
    test('value equality on all fields', () {
      const a = DiscoveredPi(bleId: 'id', name: 'pi', rssi: -50);
      expect(a, const DiscoveredPi(bleId: 'id', name: 'pi', rssi: -50));
      expect(
        a.hashCode,
        const DiscoveredPi(bleId: 'id', name: 'pi', rssi: -50).hashCode,
      );
      expect(a, isNot(const DiscoveredPi(bleId: 'x', name: 'pi', rssi: -50)));
      expect(a, isNot(const DiscoveredPi(bleId: 'id', name: 'x', rssi: -50)));
      expect(a, isNot(const DiscoveredPi(bleId: 'id', name: 'pi', rssi: -51)));
      expect(a.toString(), contains('id'));
    });
  });

  group('discoveredName', () {
    test('prefers advName', () {
      expect(discoveredName('garage-pi', 'cached'), 'garage-pi');
    });
    test('falls back to platformName', () {
      expect(discoveredName('', 'cached'), 'cached');
      expect(discoveredName('  ', 'cached'), 'cached');
    });
    test('falls back to empty', () {
      expect(discoveredName('', ''), '');
    });
  });

  group('mergeDiscovered', () {
    test('adds new Pis in first-seen order', () {
      final merged = mergeDiscovered(const [], [
        sighting('b', advName: 'pi-b'),
        sighting('a', platformName: 'pi-a'),
        sighting('c'),
      ]);
      expect(merged, const [
        DiscoveredPi(bleId: 'b', name: 'pi-b', rssi: -60),
        DiscoveredPi(bleId: 'a', name: 'pi-a', rssi: -60),
        DiscoveredPi(bleId: 'c', name: '', rssi: -60),
      ]);
    });

    test('dedupes by bleId, keeping position and updating name and rssi', () {
      const current = [
        DiscoveredPi(bleId: 'a', name: 'old', rssi: -80),
        DiscoveredPi(bleId: 'b', name: 'pi-b', rssi: -70),
      ];
      final merged = mergeDiscovered(current, [
        sighting('b', advName: 'pi-b', rssi: -40),
        sighting('a', advName: 'new', rssi: -50),
        sighting('a', advName: 'newer', rssi: -45),
      ]);
      expect(merged, const [
        DiscoveredPi(bleId: 'a', name: 'newer', rssi: -45),
        DiscoveredPi(bleId: 'b', name: 'pi-b', rssi: -40),
      ]);
    });

    test('a sighting without a name keeps the earlier name', () {
      const current = [DiscoveredPi(bleId: 'a', name: 'pi-a', rssi: -80)];
      expect(mergeDiscovered(current, [sighting('a', rssi: -70)]), const [
        DiscoveredPi(bleId: 'a', name: 'pi-a', rssi: -70),
      ]);
    });

    test('returns null when nothing changed', () {
      const current = [DiscoveredPi(bleId: 'a', name: 'pi-a', rssi: -60)];
      expect(
        mergeDiscovered(current, [sighting('a', advName: 'pi-a')]),
        isNull,
      );
      expect(mergeDiscovered(current, const []), isNull);
    });

    test('returns an unmodifiable list and leaves current untouched', () {
      final current = [const DiscoveredPi(bleId: 'a', name: 'x', rssi: -1)];
      final merged = mergeDiscovered(current, [sighting('b')])!;
      expect(() => merged.add(current.first), throwsUnsupportedError);
      expect(current, hasLength(1));
    });
  });

  group('PlatformPiDiscovery', () {
    late FakeScanPlatform platform;
    late PlatformPiDiscovery discovery;

    setUp(() {
      platform = FakeScanPlatform();
      discovery = PlatformPiDiscovery(
        platform,
        adapterSettleTimeout: const Duration(milliseconds: 10),
      );
    });

    test('emits updates on change, then closes and stops at timeout', () async {
      final events = <DiscoveryEvent>[];
      final done = Completer<void>();
      discovery
          .scan(timeout: const Duration(milliseconds: 50))
          .listen(
            events.add,
            onError: (Object e) => fail('emitted error $e'),
            onDone: done.complete,
          );
      await pump();
      expect(platform.startCalls, 1);

      platform.results.add([sighting('a', advName: 'pi-a', rssi: -70)]);
      await pump();
      // Unchanged batch → no event.
      platform.results.add([sighting('a', advName: 'pi-a', rssi: -70)]);
      await pump();
      platform.results.add([
        sighting('a', advName: 'pi-a', rssi: -50),
        sighting('b', platformName: 'pi-b'),
      ]);
      await done.future;

      expect(events, hasLength(2));
      expect((events[0] as DiscoveryUpdate).pis, const [
        DiscoveredPi(bleId: 'a', name: 'pi-a', rssi: -70),
      ]);
      expect((events[1] as DiscoveryUpdate).pis, const [
        DiscoveredPi(bleId: 'a', name: 'pi-a', rssi: -50),
        DiscoveredPi(bleId: 'b', name: 'pi-b', rssi: -60),
      ]);
      expect(platform.stopCalls, 1);
    });

    test('closes without events when nothing is found', () async {
      final events = await discovery
          .scan(timeout: const Duration(milliseconds: 10))
          .toList();
      expect(events, isEmpty);
      expect(platform.stopCalls, 1);
    });

    test('unsupported → DiscoveryFailed, no scan', () async {
      platform.supported = false;
      final events = await discovery.scan().toList();
      expect(events, hasLength(1));
      expect(
        (events.single as DiscoveryFailed).reason,
        PresenceFailureReason.unsupported,
      );
      expect(platform.startCalls, 0);
    });

    for (final (state, reason) in [
      (BluetoothAdapterState.off, PresenceFailureReason.bluetoothOff),
      (
        BluetoothAdapterState.unauthorized,
        PresenceFailureReason.permissionDenied,
      ),
      (BluetoothAdapterState.unavailable, PresenceFailureReason.unsupported),
    ]) {
      test('adapter $state → DiscoveryFailed($reason)', () async {
        platform.state = state;
        final events = await discovery.scan().toList();
        expect(events.map((e) => (e as DiscoveryFailed).reason), [reason]);
        expect(platform.startCalls, 0);
      });
    }

    test('startScan error → DiscoveryFailed, scan stopped', () async {
      platform.startError = PlatformException(
        code: 'startScan',
        message: 'Permission android.permission.BLUETOOTH_SCAN required to scan devices',
      );
      final events = await discovery.scan().toList();
      expect(events.map((e) => (e as DiscoveryFailed).reason), [
        PresenceFailureReason.permissionDenied,
      ]);
      expect(platform.stopCalls, 1);
    });

    test('scan result error → one DiscoveryFailed, closes, stops', () async {
      final events = <DiscoveryEvent>[];
      final done = Completer<void>();
      discovery.scan().listen(
        events.add,
        onError: (Object e) => fail('emitted error $e'),
        onDone: done.complete,
      );
      await pump();
      platform.results.add([sighting('a', advName: 'pi-a')]);
      await pump();
      platform.results.addError(
        FlutterBluePlusException(
          ErrorPlatform.fbp,
          'scan',
          FbpErrorCode.adapterIsOff.index,
          'adapter is off',
        ),
      );
      platform.results.addError(StateError('second'));
      await done.future;

      expect(events, hasLength(2));
      expect(events.first, isA<DiscoveryUpdate>());
      expect(
        (events.last as DiscoveryFailed).reason,
        PresenceFailureReason.bluetoothOff,
      );
      expect(platform.stopCalls, 1);
    });

    test('cancelling the subscription stops the scan', () async {
      final sub = discovery.scan().listen((_) {});
      await pump();
      expect(platform.startCalls, 1);
      await sub.cancel();
      expect(platform.stopCalls, 1);
    });

    test('cancel before the scan starts never starts it', () async {
      final sub = discovery.scan().listen((_) {});
      await sub.cancel();
      await pump();
      expect(platform.startCalls, 0);
    });

    test('scan stopped by someone else ends the discovery early', () async {
      final done = Completer<void>();
      discovery.scan().listen((_) {}, onDone: done.complete);
      await pump();
      platform.stopExternally();
      await done.future.timeout(const Duration(seconds: 1));
      expect(platform.stopCalls, 1);
    });

    test('a new scan starts only after the previous one stopped', () async {
      final first = discovery.scan().listen((_) {});
      await pump();
      unawaited(first.cancel());
      final events = <DiscoveryEvent>[];
      final second = discovery.scan().listen(events.add);
      await pump();
      await pump();
      expect(platform.calls, ['start', 'stop', 'start']);
      platform.results.add([sighting('a', advName: 'pi-a')]);
      await pump();
      expect(events, hasLength(1));
      await second.cancel();
      expect(platform.calls, ['start', 'stop', 'start', 'stop']);
    });

    test('idle completes at once when nothing ever scanned', () async {
      await discovery.idle().timeout(const Duration(seconds: 1));
    });

    test('idle waits until a cancelled scan has fully stopped', () async {
      platform.stopGate = Completer<void>();
      final sub = discovery.scan().listen((_) {});
      await pump();
      var idle = false;
      unawaited(discovery.idle().then((_) => idle = true));
      unawaited(sub.cancel());
      await pump();
      expect(platform.stopCalls, 1);
      expect(idle, isFalse);

      platform.stopGate!.complete();
      await pump();
      expect(idle, isTrue);
    });

    test('idle waits for a scan that is still running', () async {
      var idle = false;
      final done = Completer<void>();
      discovery
          .scan(timeout: const Duration(milliseconds: 30))
          .listen((_) {}, onDone: done.complete);
      await pump();
      unawaited(discovery.idle().then((_) => idle = true));
      await pump();
      expect(idle, isFalse);
      await done.future;
      await pump();
      expect(idle, isTrue);
      expect(platform.stopCalls, 1);
    });

    test('idle never throws when a scan failed', () async {
      platform.startError = StateError('boom');
      await discovery.scan().toList();
      await discovery.idle();
    });
  });
}
