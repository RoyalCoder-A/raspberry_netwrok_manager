import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/pi.dart';

/// Persistent store of the Pis saved on this device.
abstract class PiRepository {
  /// All saved Pis, in insertion order. Never throws on corrupt data.
  Future<List<Pi>> loadAll();

  /// Inserts [pi], or replaces the saved Pi with the same id in place.
  Future<void> save(Pi pi);

  /// Removes the Pi with [id]. No-op if it doesn't exist.
  Future<void> remove(String id);
}

/// [PiRepository] backed by [SharedPreferencesAsync], storing all Pis as a
/// single JSON list under [storageKey].
class SharedPrefsPiRepository implements PiRepository {
  SharedPrefsPiRepository({SharedPreferencesAsync? prefs}) : _injected = prefs;

  static const storageKey = 'pis.v1';

  final SharedPreferencesAsync? _injected;
  late final SharedPreferencesAsync _prefs =
      _injected ?? SharedPreferencesAsync();

  /// Serialises read-modify-write operations so concurrent saves don't lose
  /// updates.
  Future<void> _tail = Future.value();

  Future<T> _locked<T>(Future<T> Function() op) {
    final result = _tail.then((_) => op());
    _tail = result.then((_) {}, onError: (_) {});
    return result;
  }

  @override
  Future<List<Pi>> loadAll() => _locked(_read);

  @override
  Future<void> save(Pi pi) => _locked(() async {
    final pis = await _read();
    final index = pis.indexWhere((p) => p.id == pi.id);
    if (index == -1) {
      pis.add(pi);
    } else {
      pis[index] = pi;
    }
    await _write(pis);
  });

  @override
  Future<void> remove(String id) => _locked(() async {
    final pis = await _read();
    final before = pis.length;
    pis.removeWhere((p) => p.id == id);
    if (pis.length != before) await _write(pis);
  });

  /// Seeds a few sample Pis so the start screen can be tried before Add Pi
  /// exists. Does nothing in release/profile builds or when any Pi is saved.
  Future<void> seedIfEmptyForDebug({
    @visibleForTesting bool isDebug = kDebugMode,
  }) async {
    if (!isDebug) return;
    await _locked(() async {
      if ((await _read()).isNotEmpty) return;
      await _write(debugSeedPis);
    });
  }

  @visibleForTesting
  static const debugSeedPis = [
    Pi(id: 'seed-pi-gateway', name: 'pi-gateway', bleId: 'DC:A6:32:00:00:01'),
    Pi(id: 'seed-pi-garage', name: 'pi-garage', bleId: 'DC:A6:32:00:00:02'),
    Pi(id: 'seed-pi-lab', name: 'pi-lab', bleId: 'DC:A6:32:00:00:03'),
  ];

  Future<List<Pi>> _read() async {
    final String? raw;
    try {
      raw = await _prefs.getString(storageKey);
    } catch (e) {
      // A non-string value under our key (or a platform error) must not
      // crash the start screen.
      debugPrint('PiRepository: failed to read $storageKey: $e');
      return [];
    }
    if (raw == null) return [];

    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException catch (e) {
      debugPrint('PiRepository: malformed JSON under $storageKey: $e');
      return [];
    }
    if (decoded is! List) return [];

    final pis = <Pi>[];
    for (final entry in decoded) {
      try {
        pis.add(Pi.fromJson(entry));
      } on FormatException catch (e) {
        debugPrint('PiRepository: skipping bad entry: $e');
      }
    }
    return pis;
  }

  Future<void> _write(List<Pi> pis) => _prefs.setString(
    storageKey,
    jsonEncode([for (final p in pis) p.toJson()]),
  );
}
