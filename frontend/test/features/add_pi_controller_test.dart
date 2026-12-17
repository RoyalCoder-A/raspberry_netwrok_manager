import 'dart:async';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:raspberry_network_manager/ble/pi_discovery.dart';
import 'package:raspberry_network_manager/ble/presence_scanner.dart';
import 'package:raspberry_network_manager/features/add_pi/add_pi_controller.dart';
import 'package:raspberry_network_manager/models/pi.dart';

import 'fakes.dart';

void main() {
  late FakePiDiscovery discovery;
  late FakePiRepository repo;
  late DateTime now;

  setUp(() {
    discovery = FakePiDiscovery();
    repo = FakePiRepository([piA, piB]);
    now = DateTime(2026, 12, 17);
  });

  AddPiController make() => AddPiController(
    repository: repo,
    discovery: discovery,
    now: () => now,
    random: Random(1),
  );

  /// Ends the newest scan after it ran for its full timeout.
  Future<void> finishOnTime() async {
    now = now.add(const Duration(seconds: 15));
    await discovery.finish();
    await pumpEventQueue();
  }

  group('scanning', () {
    test('start loads saved Pis and scans; results arrive live', () async {
      final c = make();
      final done = c.start();
      await pumpEventQueue();
      expect(c.loading, isFalse);
      expect(c.saved, [piA, piB]);
      expect(discovery.calls, 1);
      expect(discovery.timeouts.single, const Duration(seconds: 15));
      expect(c.scanning, isTrue);
      expect(c.results, isEmpty);

      discovery.emit([nearC]);
      await pumpEventQueue();
      expect(c.results, [nearC]);

      discovery.emit([nearC, nearA]);
      await pumpEventQueue();
      expect(c.results, [nearC, nearA]);
      expect(c.isSaved('AA:00'), isTrue);
      expect(c.isSaved('CC:00'), isFalse);

      await finishOnTime();
      await done;
      expect(c.scanning, isFalse);
      expect(c.failure, isNull);
      expect(discovery.calls, 1);
    });

    test('a failure is exposed and ends the scan without a restart', () async {
      final c = make();
      final done = c.start();
      await pumpEventQueue();
      await discovery.fail(PresenceFailureReason.bluetoothOff);
      await done;
      expect(c.failure, PresenceFailureReason.bluetoothOff);
      expect(c.scanning, isFalse);
      expect(discovery.calls, 1);
    });

    test('rescan clears results and failure and drops the old scan', () async {
      final c = make();
      c.start();
      await pumpEventQueue();
      discovery.emit([nearC]);
      await pumpEventQueue();

      final again = c.rescan();
      await pumpEventQueue();
      expect(discovery.calls, 2);
      expect(discovery.cancelled, [0]);
      expect(c.results, isEmpty);
      expect(c.scanning, isTrue);

      // Events of the replaced scan are ignored.
      discovery.scans[0].add(const DiscoveryUpdate([nearD]));
      discovery.scans[0].add(
        const DiscoveryFailed(PresenceFailureReason.unknown),
      );
      await pumpEventQueue();
      expect(c.results, isEmpty);
      expect(c.failure, isNull);

      discovery.emit([nearA]);
      await finishOnTime();
      await again;
      expect(c.results, [nearA]);
      expect(c.scanning, isFalse);
    });

    test(
      'a scan that closes early is restarted once, keeping results',
      () async {
        final c = make();
        final done = c.start();
        await pumpEventQueue();
        discovery.emit([nearC]);
        await pumpEventQueue();

        // Stopped after 3 s of 15 (e.g. the presence scan's stopScan).
        now = now.add(const Duration(seconds: 3));
        await discovery.finish();
        await pumpEventQueue();
        expect(discovery.calls, 2);
        expect(c.scanning, isTrue);
        expect(c.results, [nearC]);

        final updatedC = DiscoveredPi(
          bleId: 'CC:00',
          name: 'pi-attic',
          rssi: -55,
        );
        discovery.emit([nearD, updatedC]);
        await pumpEventQueue();
        expect(c.results, [updatedC, nearD]);

        // A second early close ends the scan for good.
        await discovery.finish();
        await done;
        expect(discovery.calls, 2);
        expect(c.scanning, isFalse);
        expect(c.results, [updatedC, nearD]);
      },
    );

    test(
      'a scan closing within the slack of its timeout is not restarted',
      () async {
        final c = make();
        final done = c.start();
        await pumpEventQueue();
        now = now.add(const Duration(seconds: 14));
        await discovery.finish();
        await done;
        expect(discovery.calls, 1);
        expect(c.scanning, isFalse);
      },
    );

    test(
      'stop waits for the scan to fully stop and ignores later events',
      () async {
        final c = make();
        final done = c.start();
        await pumpEventQueue();
        discovery.emit([nearC]);
        await pumpEventQueue();
        discovery.stopGate = Completer<void>();

        var stopped = false;
        final stopping = c.stop().then((_) => stopped = true);
        await pumpEventQueue();
        await done;
        expect(c.scanning, isFalse);
        expect(discovery.cancelled, [0]);
        expect(stopped, isFalse);

        discovery.stopGate!.complete();
        await stopping;
        expect(stopped, isTrue);
        await discovery.idle();

        discovery.scans[0].add(const DiscoveryUpdate([nearD]));
        await pumpEventQueue();
        expect(c.results, [nearC]);
        expect(c.scanning, isFalse);
        expect(discovery.calls, 1);
      },
    );

    test('dispose cancels the scan and stops notifying', () async {
      final c = make();
      var notifications = 0;
      final done = c.start();
      await pumpEventQueue();
      c.addListener(() => notifications++);
      c.dispose();
      await done;
      expect(discovery.cancelled, [0]);

      discovery.emit([nearC]);
      await pumpEventQueue();
      expect(notifications, 0);
      await c.rescan();
      expect(discovery.calls, 1);
    });

    test('a throwing repository still scans with nothing saved', () async {
      repo = FakePiRepository(const [], StateError('boom'));
      final c = make();
      c.start();
      await pumpEventQueue();
      expect(c.saved, isEmpty);
      expect(discovery.calls, 1);
    });
  });

  group('names', () {
    Future<AddPiController> started([List<Pi>? saved]) async {
      if (saved != null) repo = FakePiRepository(saved);
      final c = make();
      c.start();
      await pumpEventQueue();
      return c;
    }

    test('suggestName uses the advertised name when free', () async {
      final c = await started();
      expect(c.suggestName(nearC), 'pi-attic');
      expect(
        c.suggestName(const DiscoveredPi(bleId: 'X', name: ' pi-x ', rssi: 0)),
        'pi-x',
      );
    });

    test('suggestName adds the first free number suffix', () async {
      final c = await started([
        piA,
        const Pi(id: 'c', name: 'PI-ATTIC', bleId: 'X1'),
        const Pi(id: 'd', name: 'pi-attic 2', bleId: 'X2'),
      ]);
      expect(c.suggestName(nearC), 'pi-attic 3');
    });

    test('suggestName falls back to Raspberry Pi', () async {
      final c = await started([
        const Pi(id: 'c', name: 'Raspberry Pi', bleId: 'X1'),
      ]);
      const unnamed = DiscoveredPi(bleId: 'Z', name: '  ', rssi: 0);
      expect(c.suggestName(unnamed), 'Raspberry Pi 2');
    });

    test('suggestName stays within the length limit', () async {
      final long = 'p' * 40;
      final c = await started([Pi(id: 'c', name: 'p' * 32, bleId: 'X1')]);
      final s = c.suggestName(DiscoveredPi(bleId: 'Z', name: long, rssi: 0));
      expect(s, '${'p' * 30} 2');
      expect(c.validateName(s), isNull);
    });

    test('validateName rejects empty, too long and duplicate names', () async {
      final c = await started();
      expect(c.validateName(''), 'Enter a name.');
      expect(c.validateName('   '), 'Enter a name.');
      expect(c.validateName('a' * 33), 'Use 32 characters or fewer.');
      expect(c.validateName(' ${'a' * 32} '), isNull);
      expect(
        c.validateName('  PI-Garage '),
        'Another Pi already has this name.',
      );
      expect(c.validateName('pi-attic'), isNull);
    });
  });

  group('add', () {
    test('saves a trimmed name with a fresh unique id', () async {
      final c = make();
      c.start();
      await pumpEventQueue();

      final added = await c.add(nearC, '  Attic  ');
      expect(added, isNotNull);
      expect(added!.name, 'Attic');
      expect(added.bleId, 'CC:00');
      expect(added.id, isNotEmpty);
      expect(repo.pis.last, added);
      expect(c.isSaved('CC:00'), isTrue);

      final other = await c.add(nearD, 'Shed');
      expect(other!.id, isNot(added.id));
      expect({for (final p in repo.pis) p.id}.length, repo.pis.length);
    });

    test('does not save a Pi saved meanwhile', () async {
      final c = make();
      c.start();
      await pumpEventQueue();
      repo.pis.add(const Pi(id: 'x', name: 'elsewhere', bleId: 'CC:00'));

      expect(await c.add(nearC, 'Attic'), isNull);
      expect(repo.pis.where((p) => p.bleId == 'CC:00'), hasLength(1));
      expect(c.isSaved('CC:00'), isTrue);
    });

    test('re-checks the name against storage', () async {
      final c = make();
      c.start();
      await pumpEventQueue();
      expect(c.validateName('attic'), isNull);
      repo.pis.add(const Pi(id: 'x', name: 'Attic', bleId: 'QQ'));

      expect(await c.add(nearC, 'attic'), isNull);
      expect(c.validateName('attic'), 'Another Pi already has this name.');
      expect(repo.pis.where((p) => p.bleId == 'CC:00'), isEmpty);
    });

    test('rejects an invalid name', () async {
      final c = make();
      c.start();
      await pumpEventQueue();
      expect(await c.add(nearC, ' '), isNull);
      expect(await c.add(nearC, 'pi-gateway'), isNull);
      expect(repo.pis, [piA, piB]);
    });
  });
}
