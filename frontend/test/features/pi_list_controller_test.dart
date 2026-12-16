import 'package:flutter_test/flutter_test.dart';
import 'package:raspberry_network_manager/ble/presence_scanner.dart';
import 'package:raspberry_network_manager/features/pi_list/pi_list_controller.dart';

import 'fakes.dart';

void main() {
  late FakePresenceScanner scanner;

  setUp(() => scanner = FakePresenceScanner());

  PiListController make([FakePiRepository? repo]) => PiListController(
    repository: repo ?? FakePiRepository([piA, piB]),
    scanner: scanner,
  );

  test('load reads Pis, scans, and maps presence to status', () async {
    final c = make();
    final done = c.load();
    await pumpEventQueue();
    expect(c.loading, isFalse);
    expect(c.pis, [piA, piB]);
    expect(c.scanning, isTrue);
    expect(c.statusOf(piA), PiStatus.scanning);

    scanner.completeLast(const PresenceSeen({'AA:00'}));
    await done;
    expect(c.scanning, isFalse);
    expect(c.statusOf(piA), PiStatus.available);
    expect(c.statusOf(piB), PiStatus.unavailable);
    expect(c.failure, isNull);
  });

  test('failure marks every Pi unavailable and exposes the reason', () async {
    final c = make();
    final done = c.load();
    await pumpEventQueue();
    scanner.completeLast(
      const PresenceFailure(PresenceFailureReason.bluetoothOff),
    );
    await done;
    expect(c.failure, PresenceFailureReason.bluetoothOff);
    expect(c.statusOf(piA), PiStatus.unavailable);
    expect(c.statusOf(piB), PiStatus.unavailable);
  });

  test('a successful rescan clears a previous failure', () async {
    final c = make();
    final done = c.load();
    await pumpEventQueue();
    scanner.completeLast(const PresenceFailure(PresenceFailureReason.unknown));
    await done;

    final again = c.rescan();
    scanner.completeLast(const PresenceSeen({'BB:00'}));
    await again;
    expect(c.failure, isNull);
    expect(c.statusOf(piB), PiStatus.available);
  });

  test('results of a stale scan are ignored', () async {
    final c = make();
    final first = c.load();
    await pumpEventQueue();
    final second = c.rescan();
    expect(scanner.calls, 2);

    // The older scan finishes first; its result must not count.
    scanner.scans[0].complete(const PresenceSeen({'AA:00'}));
    await first;
    expect(c.scanning, isTrue);
    expect(c.statusOf(piA), PiStatus.scanning);

    scanner.scans[1].complete(const PresenceSeen({'BB:00'}));
    await second;
    expect(c.scanning, isFalse);
    expect(c.statusOf(piA), PiStatus.unavailable);
    expect(c.statusOf(piB), PiStatus.available);
  });

  test('a stale failure does not replace newer results', () async {
    final c = make();
    final first = c.load();
    await pumpEventQueue();
    final second = c.rescan();
    scanner.scans[1].complete(const PresenceSeen({'AA:00'}));
    await second;
    scanner.scans[0].complete(
      const PresenceFailure(PresenceFailureReason.bluetoothOff),
    );
    await first;
    expect(c.failure, isNull);
    expect(c.statusOf(piA), PiStatus.available);
  });

  test('does not notify after dispose', () async {
    final c = make();
    var notifications = 0;
    c.addListener(() => notifications++);
    final done = c.load();
    await pumpEventQueue();
    final before = notifications;
    c.dispose();

    scanner.completeLast(const PresenceSeen({'AA:00'}));
    await done;
    expect(notifications, before);
    // Calling rescan after dispose is a no-op and doesn't throw.
    await c.rescan();
    expect(scanner.calls, 1);
  });

  test('dispose while loading does not notify or scan', () async {
    final c = make();
    var notifications = 0;
    final done = c.load();
    c.addListener(() => notifications++);
    c.dispose();
    await done;
    expect(notifications, 0);
    expect(scanner.calls, 0);
  });

  test('a throwing repository yields an empty list without scanning', () async {
    final c = make(FakePiRepository(const [], StateError('boom')));
    await c.load();
    expect(c.loading, isFalse);
    expect(c.pis, isEmpty);
    expect(scanner.calls, 0);
  });
}
