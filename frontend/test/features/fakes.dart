import 'dart:async';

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

  @override
  Future<void> save(Pi pi) async => pis.add(pi);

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

const piA = Pi(id: 'a', name: 'pi-gateway', bleId: 'AA:00');
const piB = Pi(id: 'b', name: 'pi-garage', bleId: 'BB:00');
