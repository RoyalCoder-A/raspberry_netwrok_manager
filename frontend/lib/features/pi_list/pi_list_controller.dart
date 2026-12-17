import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../ble/presence_scanner.dart';
import '../../data/pi_repository.dart';
import '../../models/pi.dart';

/// What the start screen shows for one saved Pi.
enum PiStatus {
  /// A scan is running and the Pi hasn't been seen yet.
  scanning,

  /// The Pi was seen advertising in the running or the latest scan.
  available,

  /// The Pi wasn't seen, or the scanner couldn't run.
  unavailable,
}

/// State of the start screen: the saved Pis and which of them are nearby.
///
/// Presence comes from BLE scans. A Pi becomes available as soon as the
/// running scan sees it; the scan ends early once every saved Pi was seen.
/// Only the newest scan counts: events of a scan that a later [rescan] or
/// [stop] replaced are dropped.
class PiListController extends ChangeNotifier {
  PiListController({required this._repository, required this._scanner});

  final PiRepository _repository;
  final PresenceScanner _scanner;

  bool _loading = true;
  List<Pi> _pis = const [];

  /// Pis seen by the latest finished scan.
  Set<String> _seen = const {};

  /// Pis seen so far by the running scan.
  Set<String> _current = const {};
  PresenceFailureReason? _failure;
  bool _scanning = false;
  int _generation = 0;
  StreamSubscription<PresenceResult>? _sub;
  Completer<void>? _scanDone;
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
    if (_current.contains(pi.bleId)) return PiStatus.available;
    if (!_scanning) return PiStatus.unavailable;
    // Keep showing what the previous scan saw until this one ends, so a
    // rescan doesn't flicker Available → Scanning → Available.
    return _seen.contains(pi.bleId) ? PiStatus.available : PiStatus.scanning;
  }

  /// Reads the saved Pis, then starts a scan for them if there are any.
  /// Completes once the scan has started, not when it ends.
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
    // The saved Pis may have changed: always start a fresh scan. Don't wait
    // for it; [rescan] joins it and [stop] ends it.
    if (_pis.isNotEmpty) unawaited(_startScan());
  }

  /// Starts a presence scan, or joins the one already running (restarting
  /// would only add to Android's limit of 5 scan starts per 30 s, after
  /// which scans silently find nothing). Completes when the scan ends (or is
  /// replaced or stopped).
  Future<void> rescan() {
    if (_disposed) return Future.value();
    final running = _scanDone;
    if (_scanning && running != null) return running.future;
    return _startScan();
  }

  /// Starts a new presence scan, replacing a running one.
  Future<void> _startScan() {
    if (_disposed) return Future.value();
    final generation = ++_generation;
    _cancelSub();
    _finishScan();
    final done = Completer<void>();
    _scanDone = done;
    _current = const {};
    _scanning = true;
    _notify();

    Stream<PresenceResult> stream;
    try {
      stream = _scanner.scan(wanted: {for (final pi in _pis) pi.bleId});
    } catch (e) {
      // The scanner promises not to throw; don't trust it with the UI.
      debugPrint('PiListController: scan threw: $e');
      _end(generation, PresenceFailureReason.unknown);
      return done.future;
    }
    // The previous notice stays up until this scan sees a Pi or ends.
    PresenceFailureReason? scanFailure;
    _sub = stream.listen(
      (result) {
        if (_disposed || generation != _generation) return;
        switch (result) {
          case PresenceSeen(:final bleIds):
            _current = Set.unmodifiable(bleIds);
            if (scanFailure == null) _failure = null;
          case PresenceFailure(:final reason):
            scanFailure = reason;
            _failure = reason;
        }
        _notify();
      },
      onError: (Object e) {
        // The scanner promises not to emit errors; don't trust it.
        debugPrint('PiListController: scan error: $e');
        if (_disposed || generation != _generation) return;
        scanFailure ??= PresenceFailureReason.unknown;
        _failure = scanFailure;
        _notify();
      },
      onDone: () => _end(generation, scanFailure),
      cancelOnError: false,
    );
    return done.future;
  }

  /// Stops the running scan, ignoring its further events. Completes once the
  /// scanner has fully stopped it, so another BLE scan can start safely.
  Future<void> stop() async {
    ++_generation;
    final sub = _sub;
    _sub = null;
    if (_scanning) {
      _seen = _current;
      _scanning = false;
      _notify();
    }
    _finishScan();
    await sub?.cancel();
  }

  /// Ends the scan of [generation]: what it saw and its [failure] (if any)
  /// become the latest result.
  void _end(int generation, PresenceFailureReason? failure) {
    if (_disposed || generation != _generation) return;
    _sub = null;
    _seen = _current;
    _failure = failure;
    _scanning = false;
    _finishScan();
    _notify();
  }

  void _cancelSub() {
    final sub = _sub;
    _sub = null;
    if (sub != null) unawaited(sub.cancel());
  }

  void _finishScan() {
    final done = _scanDone;
    _scanDone = null;
    if (done != null && !done.isCompleted) done.complete();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  /// Stops the running scan.
  @override
  void dispose() {
    _disposed = true;
    _cancelSub();
    _finishScan();
    super.dispose();
  }
}
