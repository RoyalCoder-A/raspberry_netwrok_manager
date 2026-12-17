import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../../ble/pi_discovery.dart';
import '../../ble/presence_scanner.dart';
import '../../data/pi_repository.dart';
import '../../models/pi.dart';

/// State of the Add Pi screen: the saved Pis and the Pis found nearby.
///
/// Only the newest discovery counts: events of a scan that a later [rescan]
/// replaced are dropped.
class AddPiController extends ChangeNotifier {
  AddPiController({
    required this._repository,
    required this._discovery,
    this.scanTimeout = const Duration(seconds: 15),
    this.earlyEndSlack = const Duration(seconds: 2),
    DateTime Function()? now,
    Random? random,
  }) : _now = now ?? DateTime.now,
       _random = random ?? _defaultRandom();

  /// Longest name a saved Pi may have, in characters (after trimming).
  static const maxNameLength = 32;

  /// Suggested name for a Pi that advertises no name.
  static const fallbackName = 'Raspberry Pi';

  final PiRepository _repository;
  final PiDiscovery _discovery;
  final DateTime Function() _now;
  final Random _random;

  /// How long each discovery scan runs.
  final Duration scanTimeout;

  /// A scan that closes (without failing) more than this before its timeout
  /// was stopped by someone else, e.g. the start screen's presence scan
  /// calling `stopScan` on the shared flutter_blue_plus scan. It is restarted
  /// once.
  final Duration earlyEndSlack;

  bool _loading = true;
  List<Pi> _saved = const [];
  List<DiscoveredPi> _results = const [];
  bool _scanning = false;
  PresenceFailureReason? _failure;
  int _generation = 0;
  StreamSubscription<DiscoveryEvent>? _sub;
  Completer<void>? _scanDone;
  bool _disposed = false;

  /// True until the saved Pis have been read.
  bool get loading => _loading;

  /// Pis found by the newest scan, in first-seen order.
  List<DiscoveredPi> get results => _results;

  /// True while the newest scan is running.
  bool get scanning => _scanning;

  /// Why the newest scan couldn't run, if it couldn't.
  PresenceFailureReason? get failure => _failure;

  /// Saved Pis, in storage order.
  List<Pi> get saved => _saved;

  /// Whether a Pi with [bleId] is already saved.
  bool isSaved(String bleId) => _saved.any((p) => p.bleId == bleId);

  /// Reads the saved Pis, then starts scanning. Completes when the scan ends.
  Future<void> start() async {
    _saved = await _loadSaved();
    if (_disposed) return;
    _loading = false;
    _notify();
    await rescan();
  }

  /// Starts a new discovery scan, dropping the previous results. Completes
  /// when that scan ends (or is replaced).
  Future<void> rescan() {
    if (_disposed) return Future.value();
    _results = const [];
    _failure = null;
    _finishScan();
    final done = Completer<void>();
    _scanDone = done;
    _startScan(++_generation, restarted: false);
    return done.future;
  }

  void _startScan(int generation, {required bool restarted}) {
    _cancelSub();
    _scanning = true;
    _notify();

    final startedAt = _now();
    final before = _results;
    var failed = false;
    _sub = _discovery
        .scan(timeout: scanTimeout)
        .listen(
          (event) {
            if (_disposed || generation != _generation) return;
            switch (event) {
              case DiscoveryUpdate(:final pis):
                _results = _mergeResults(before, pis);
              case DiscoveryFailed(:final reason):
                failed = true;
                _failure = reason;
            }
            _notify();
          },
          onError: (Object e) {
            // The discovery promises not to emit errors; don't trust it.
            debugPrint('AddPiController: discovery error: $e');
            if (_disposed || generation != _generation) return;
            failed = true;
            _failure = PresenceFailureReason.unknown;
            _notify();
          },
          onDone: () {
            if (_disposed || generation != _generation) return;
            _sub = null;
            final ranFor = _now().difference(startedAt);
            final endedEarly = scanTimeout - ranFor > earlyEndSlack;
            if (!failed && endedEarly && !restarted) {
              debugPrint('AddPiController: scan ended early; restarting');
              _startScan(generation, restarted: true);
              return;
            }
            _scanning = false;
            _finishScan();
            _notify();
          },
          cancelOnError: false,
        );
  }

  /// Stops the running scan, ignoring its further events. Completes once the
  /// discovery has fully stopped it, so another BLE scan can start safely.
  Future<void> stop() async {
    ++_generation;
    final sub = _sub;
    _sub = null;
    if (_scanning) {
      _scanning = false;
      _notify();
    }
    _finishScan();
    await sub?.cancel();
  }

  /// [current] with [update] merged in: known Pis keep their position and get
  /// the latest name and signal, new ones are appended in [update]'s order.
  static List<DiscoveredPi> _mergeResults(
    List<DiscoveredPi> current,
    List<DiscoveredPi> update,
  ) {
    if (current.isEmpty) return List.unmodifiable(update);
    final byId = <String, DiscoveredPi>{for (final p in current) p.bleId: p};
    for (final p in update) {
      byId[p.bleId] = p;
    }
    return List.unmodifiable(byId.values);
  }

  /// A name for [pi] that no saved Pi uses: the advertised name, else
  /// [fallbackName], with ` 2`, ` 3`, … appended if it's taken.
  String suggestName(DiscoveredPi pi) {
    var base = pi.name.trim();
    if (base.isEmpty) base = fallbackName;
    for (var n = 1; ; n++) {
      final suffix = n == 1 ? '' : ' $n';
      final room = maxNameLength - suffix.length;
      final stem = base.length > room ? base.substring(0, room).trim() : base;
      final candidate = '$stem$suffix';
      if (!_nameTaken(candidate)) return candidate;
    }
  }

  /// Error message for [name], or `null` if it can be saved.
  String? validateName(String name) {
    final trimmed = name.trim();
    if (trimmed.isEmpty) return 'Enter a name.';
    if (trimmed.length > maxNameLength) {
      return 'Use $maxNameLength characters or fewer.';
    }
    if (_nameTaken(trimmed)) return 'Another Pi already has this name.';
    return null;
  }

  bool _nameTaken(String name) {
    final key = name.trim().toLowerCase();
    return _saved.any((p) => p.name.trim().toLowerCase() == key);
  }

  /// Saves [pi] under [name] (trimmed). Re-reads storage first and returns
  /// `null` without saving if the name is no longer valid or the Pi was
  /// saved in the meantime. Throws if storage fails to write.
  Future<Pi?> add(DiscoveredPi pi, String name) async {
    _saved = await _loadSaved();
    _notify();
    if (isSaved(pi.bleId) || validateName(name) != null) return null;

    final newPi = Pi(id: _newId(), name: name.trim(), bleId: pi.bleId);
    await _repository.save(newPi);
    _saved = List.unmodifiable([..._saved, newPi]);
    _notify();
    return newPi;
  }

  Future<List<Pi>> _loadSaved() async {
    try {
      return List.unmodifiable(await _repository.loadAll());
    } catch (e) {
      debugPrint('AddPiController: loading Pis failed: $e');
      return const [];
    }
  }

  /// Microsecond timestamp plus 32 random bits, both base 36/hex.
  String _newId() {
    String make() {
      final time = _now().microsecondsSinceEpoch.toRadixString(36);
      final rand = _random.nextInt(1 << 32).toRadixString(16).padLeft(8, '0');
      return '$time-$rand';
    }

    var id = make();
    while (_saved.any((p) => p.id == id)) {
      id = make();
    }
    return id;
  }

  static Random _defaultRandom() {
    try {
      return Random.secure();
    } on UnsupportedError {
      return Random();
    }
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
