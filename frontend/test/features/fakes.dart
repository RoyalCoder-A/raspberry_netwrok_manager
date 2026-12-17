import 'dart:async';

import 'package:raspberry_network_manager/ble/pi_discovery.dart';
import 'package:raspberry_network_manager/ble/presence_scanner.dart';
import 'package:raspberry_network_manager/data/pi_repository.dart';
import 'package:raspberry_network_manager/models/pi.dart';

class FakePiRepository implements PiRepository {
  FakePiRepository([List<Pi> pis = const [], this.error]) : pis = [...pis];

  final List<Pi> pis;
  final Object? error;

  @override
  Future<List<Pi>> loadAll() async {
    if (error != null) throw error!;
    return [...pis];
  }

  /// When set, save doesn't finish until it completes.
  Completer<void>? saveGate;

  @override
  Future<void> save(Pi pi) async {
    await saveGate?.future;
    pis.add(pi);
  }

  @override
  Future<void> remove(String id) async => pis.removeWhere((p) => p.id == id);
}

/// Scanner whose scans stay pending until the test completes them.
class FakePresenceScanner implements PresenceScanner {
  final List<Completer<PresenceResult>> scans = [];

  int get calls => scans.length;

  /// Every scan started so far that hasn't been completed.
  Iterable<Completer<PresenceResult>> get pending =>
      scans.where((c) => !c.isCompleted);

  @override
  Future<PresenceResult> scan({Duration timeout = const Duration(seconds: 8)}) {
    final c = Completer<PresenceResult>();
    scans.add(c);
    return c.future;
  }

  void completeLast(PresenceResult result) => scans.last.complete(result);

  void completeAllPending(PresenceResult result) {
    for (final c in pending.toList()) {
      c.complete(result);
    }
  }
}

/// Discovery whose scans are [StreamController]s the test drives.
class FakePiDiscovery implements PiDiscovery {
  final List<StreamController<DiscoveryEvent>> scans = [];
  final List<Duration> timeouts = [];

  /// Indexes of scans whose subscription was cancelled before they closed.
  final List<int> cancelled = [];

  /// When set, a cancelled scan finishes stopping (its cancel future and
  /// [idle]) only once this completes, like a slow `stopScan`.
  Completer<void>? stopGate;

  final List<Completer<void>> _stopped = [];
  int idleCalls = 0;

  @override
  Future<void> idle() {
    idleCalls++;
    return Future.wait([for (final s in _stopped) s.future]);
  }

  int get calls => scans.length;

  StreamController<DiscoveryEvent> get last => scans.last;

  @override
  Stream<DiscoveryEvent> scan({
    Duration timeout = const Duration(seconds: 15),
  }) {
    final index = scans.length;
    final stopped = Completer<void>();
    void markStopped() {
      if (!stopped.isCompleted) stopped.complete();
    }

    late final StreamController<DiscoveryEvent> c;
    c = StreamController<DiscoveryEvent>(
      onCancel: () async {
        if (!c.isClosed) {
          cancelled.add(index);
          await stopGate?.future;
        }
        markStopped();
      },
    );
    _stopped.add(stopped);
    scans.add(c);
    timeouts.add(timeout);
    return c.stream;
  }

  /// Emits all Pis seen so far on the newest scan.
  void emit(List<DiscoveredPi> pis) => last.add(DiscoveryUpdate(pis));

  /// Fails the newest scan and closes it.
  Future<void> fail(PresenceFailureReason reason) async {
    last.add(DiscoveryFailed(reason));
    await finish();
  }

  /// Ends the newest scan.
  Future<void> finish() {
    final stopped = _stopped.last;
    return last.close().whenComplete(() {
      if (!stopped.isCompleted) stopped.complete();
    });
  }
}

const nearA = DiscoveredPi(bleId: 'AA:00', name: 'pi-gateway', rssi: -50);
const nearC = DiscoveredPi(bleId: 'CC:00', name: 'pi-attic', rssi: -70);
const nearD = DiscoveredPi(bleId: 'DD:00', name: 'pi-shed', rssi: -85);

const piA = Pi(id: 'a', name: 'pi-gateway', bleId: 'AA:00');
const piB = Pi(id: 'b', name: 'pi-garage', bleId: 'BB:00');
