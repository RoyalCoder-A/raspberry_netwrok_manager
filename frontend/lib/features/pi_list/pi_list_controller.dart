import 'package:flutter/foundation.dart';

import '../../ble/presence_scanner.dart';
import '../../data/pi_repository.dart';
import '../../models/pi.dart';

/// What the start screen shows for one saved Pi.
enum PiStatus {
  /// A scan is running and the Pi hasn't been seen yet.
  scanning,

  /// The Pi was seen advertising in the latest scan.
  available,

  /// The Pi wasn't seen, or the scanner couldn't run.
  unavailable,
}

/// State of the start screen: the saved Pis and which of them are nearby.
///
/// Presence comes from short BLE scans. Only the newest scan counts: results
/// of a scan that a later [rescan] replaced are dropped.
class PiListController extends ChangeNotifier {
  PiListController({required this._repository, required this._scanner});

  final PiRepository _repository;
  final PresenceScanner _scanner;

  bool _loading = true;
  List<Pi> _pis = const [];
  Set<String> _seen = const {};
  PresenceFailureReason? _failure;
  bool _scanning = false;
  int _generation = 0;
  bool _disposed = false;

  /// True until the saved Pis have been read.
  bool get loading => _loading;

  /// Saved Pis, in storage order.
  List<Pi> get pis => _pis;

  /// Why the latest scan couldn't run, if it couldn't.
  PresenceFailureReason? get failure => _failure;

  /// True while the newest scan is running.
  bool get scanning => _scanning;

  PiStatus statusOf(Pi pi) {
    if (_seen.contains(pi.bleId)) return PiStatus.available;
    return _scanning ? PiStatus.scanning : PiStatus.unavailable;
  }

  /// Reads the saved Pis, then scans for them if there are any.
  Future<void> load() async {
    _loading = true;
    _notify();
    List<Pi> pis;
    try {
      pis = await _repository.loadAll();
    } catch (e) {
      debugPrint('PiListController: loading Pis failed: $e');
      pis = const [];
    }
    if (_disposed) return;
    _pis = List.unmodifiable(pis);
    _loading = false;
    _notify();
    if (_pis.isNotEmpty) await rescan();
  }

  /// Starts a new presence scan. Completes when that scan finishes.
  Future<void> rescan() async {
    if (_disposed) return;
    final generation = ++_generation;
    _scanning = true;
    _notify();

    PresenceResult result;
    try {
      result = await _scanner.scan();
    } catch (e) {
      // The scanner promises not to throw; don't trust it with the UI.
      debugPrint('PiListController: scan threw: $e');
      result = const PresenceFailure(PresenceFailureReason.unknown);
    }
    if (_disposed || generation != _generation) return;

    switch (result) {
      case PresenceSeen(:final bleIds):
        _seen = Set.unmodifiable(bleIds);
        _failure = null;
      case PresenceFailure(:final reason):
        _seen = const {};
        _failure = reason;
    }
    _scanning = false;
    _notify();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
