import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:raspberry_network_manager/data/pi_repository.dart';
import 'package:raspberry_network_manager/models/pi.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';

void main() {
  const key = SharedPrefsPiRepository.storageKey;
  const a = Pi(id: 'a', name: 'pi-a', bleId: 'AA');
  const b = Pi(id: 'b', name: 'pi-b', bleId: 'BB');
  const c = Pi(id: 'c', name: 'pi-c', bleId: 'CC');

  late SharedPrefsPiRepository repo;

  void useStore(Map<String, Object> data) {
    SharedPreferencesAsyncPlatform.instance =
        InMemorySharedPreferencesAsync.withData(data);
    repo = SharedPrefsPiRepository(prefs: SharedPreferencesAsync());
  }

  setUp(() => useStore({}));

  test('empty storage loads []', () async {
    expect(await repo.loadAll(), isEmpty);
  });

  test('loads stored Pis in order', () async {
    useStore({
      key: jsonEncode([b.toJson(), a.toJson()]),
    });
    expect(await repo.loadAll(), [b, a]);
  });

  test('save inserts new Pis at the end', () async {
    await repo.save(a);
    await repo.save(b);
    expect(await repo.loadAll(), [a, b]);
  });

  test('save replaces an existing Pi by id, keeping its position', () async {
    await repo.save(a);
    await repo.save(b);
    await repo.save(c);
    final renamed = b.copyWith(name: 'renamed', bleId: 'B2');
    await repo.save(renamed);
    expect(await repo.loadAll(), [a, renamed, c]);
  });

  test('concurrent saves are not lost', () async {
    await Future.wait([repo.save(a), repo.save(b), repo.save(c)]);
    expect(await repo.loadAll(), [a, b, c]);
  });

  test('remove deletes by id; unknown id is a no-op', () async {
    await repo.save(a);
    await repo.save(b);
    await repo.remove('a');
    expect(await repo.loadAll(), [b]);
    await repo.remove('missing');
    expect(await repo.loadAll(), [b]);
  });

  test('persists across repository instances', () async {
    await repo.save(a);
    final other = SharedPrefsPiRepository(prefs: SharedPreferencesAsync());
    expect(await other.loadAll(), [a]);
  });

  group('malformed storage', () {
    final cases = <String, Object>{
      'invalid JSON': '{not json',
      'JSON object instead of list': jsonEncode({'id': 'a'}),
      'JSON string': jsonEncode('hello'),
      'non-string value': 42,
    };
    cases.forEach((label, value) {
      test('$label loads []', () async {
        useStore({key: value});
        expect(await repo.loadAll(), isEmpty);
      });
    });

    test('bad entries are skipped, good ones kept', () async {
      useStore({
        key: jsonEncode([
          a.toJson(),
          {'id': 1},
          'junk',
          null,
          b.toJson(),
        ]),
      });
      expect(await repo.loadAll(), [a, b]);
    });

    test('save over malformed data starts a fresh list', () async {
      useStore({key: '{not json'});
      await repo.save(a);
      expect(await repo.loadAll(), [a]);
    });
  });

  group('seedIfEmptyForDebug', () {
    test('seeds sample Pis when storage is empty', () async {
      await repo.seedIfEmptyForDebug(isDebug: true);
      final pis = await repo.loadAll();
      expect(pis, SharedPrefsPiRepository.debugSeedPis);
      expect(pis.length, inInclusiveRange(2, 3));
    });

    test('does nothing when a Pi is already saved', () async {
      await repo.save(a);
      await repo.seedIfEmptyForDebug(isDebug: true);
      expect(await repo.loadAll(), [a]);
    });

    test('does nothing outside debug builds', () async {
      await repo.seedIfEmptyForDebug(isDebug: false);
      expect(await repo.loadAll(), isEmpty);
    });

    test('is idempotent', () async {
      await repo.seedIfEmptyForDebug(isDebug: true);
      await repo.seedIfEmptyForDebug(isDebug: true);
      expect(await repo.loadAll(), SharedPrefsPiRepository.debugSeedPis);
    });
  });
}
