import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:raspberry_network_manager/ble/presence_scanner.dart';
import 'package:raspberry_network_manager/design_system/design_system.dart';
import 'package:raspberry_network_manager/features/add_pi/add_pi_page.dart';
import 'package:raspberry_network_manager/features/manage_pi/manage_pi_page.dart';
import 'package:raspberry_network_manager/features/pi_list/large_app_bar.dart';
import 'package:raspberry_network_manager/features/pi_list/pi_list_page.dart';
import 'package:raspberry_network_manager/models/pi.dart';

import 'fakes.dart';

void main() {
  late FakePresenceScanner scanner;
  late FakePiDiscovery discovery;
  late FakePiRepository repo;

  setUp(() {
    scanner = FakePresenceScanner();
    discovery = FakePiDiscovery();
  });

  Future<void> pumpPage(
    WidgetTester tester, {
    List<Pi> pis = const [piA, piB],
    ThemeData? theme,
  }) async {
    repo = FakePiRepository(pis);
    await tester.pumpWidget(
      MaterialApp(
        theme: theme ?? KeelTheme.light,
        home: PiListPage(
          repository: repo,
          scanner: scanner,
          discovery: discovery,
        ),
      ),
    );
    await tester.pump(); // repository load
    await tester.pump(); // scan started
  }

  Finder statusOfRow(String name, String status) => find.descendant(
    of: find.ancestor(of: find.text(name), matching: find.byType(KeelListRow)),
    matching: find.text(status),
  );

  Finder manageButton() => find.widgetWithText(FilledButton, 'Manage');

  group('AC3.1 names and status', () {
    testWidgets('shows Scanning while the scan is pending, then presence', (
      tester,
    ) async {
      await pumpPage(tester);

      expect(find.text('Pis'), findsOneWidget);
      expect(find.text('pi-gateway'), findsOneWidget);
      expect(find.text('pi-garage'), findsOneWidget);
      expect(find.text('SAVED · 2'), findsOneWidget);
      expect(statusOfRow('pi-gateway', 'Scanning'), findsOneWidget);
      expect(statusOfRow('pi-garage', 'Scanning'), findsOneWidget);

      scanner.completeLast(const PresenceSeen({'AA:00'}));
      await tester.pumpAndSettle();

      expect(statusOfRow('pi-gateway', 'Available'), findsOneWidget);
      expect(statusOfRow('pi-garage', 'Not in range'), findsOneWidget);
      expect(find.text('Scanning'), findsNothing);
    });

    testWidgets('renders in the dark theme', (tester) async {
      await pumpPage(tester, theme: KeelTheme.dark);
      scanner.completeLast(const PresenceSeen({'AA:00', 'BB:00'}));
      await tester.pumpAndSettle();
      expect(find.text('Available'), findsNWidgets(2));
      expect(tester.takeException(), isNull);
    });
  });

  group('AC3.2 Manage', () {
    testWidgets('only available rows have Manage; it opens ManagePiPage', (
      tester,
    ) async {
      await pumpPage(tester);
      expect(manageButton(), findsNothing);

      scanner.completeLast(const PresenceSeen({'BB:00'}));
      await tester.pumpAndSettle();

      expect(manageButton(), findsOneWidget);
      expect(
        find.descendant(
          of: find.ancestor(
            of: find.text('pi-garage'),
            matching: find.byType(KeelListRow),
          ),
          matching: manageButton(),
        ),
        findsOneWidget,
      );

      await tester.tap(manageButton());
      await tester.pumpAndSettle();

      final page = tester.widget<ManagePiPage>(find.byType(ManagePiPage));
      expect(page.pi, piB);
      expect(find.text('pi-garage'), findsOneWidget);
      expect(find.text('Coming soon'), findsOneWidget);
      expect(find.text("Managing pi-garage isn't available yet."), findsOne);

      // Back button returns to the list.
      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      expect(find.byType(ManagePiPage), findsNothing);
      expect(find.text('Pis'), findsOneWidget);
    });
  });

  group('AC3.3 Add Pi', () {
    testWidgets('with Pis, the FAB opens AddPiPage', (tester) async {
      await pumpPage(tester);
      await tester.pumpAndSettle(); // FAB entrance animation
      final fab = find.byType(FloatingActionButton);
      expect(fab, findsOneWidget);
      expect(find.byTooltip('Add Pi'), findsOneWidget);
      expect(find.text('No Pis yet'), findsNothing);

      await tester.tap(fab);
      await tester.pumpAndSettle();
      expect(find.byType(AddPiPage), findsOneWidget);
      expect(discovery.calls, 1);
    });

    testWidgets('with no Pis, the empty state button opens AddPiPage', (
      tester,
    ) async {
      await pumpPage(tester, pis: const []);
      expect(find.byType(FloatingActionButton), findsNothing);
      expect(find.text('No Pis yet'), findsOneWidget);
      expect(find.byType(KeelList), findsNothing);

      final button = find.widgetWithText(FilledButton, 'Add Pi');
      expect(button, findsOneWidget);
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(find.byType(AddPiPage), findsOneWidget);
      expect(discovery.calls, 1);
    });

    testWidgets('adding a Pi returns to the list, which reloads and rescans', (
      tester,
    ) async {
      await pumpPage(tester);
      scanner.completeLast(const PresenceSeen({}));
      await tester.pumpAndSettle();
      expect(scanner.calls, 1);

      await tester.tap(find.byType(FloatingActionButton));
      await tester.pumpAndSettle();
      discovery.emit([nearA, nearC]);
      await tester.pumpAndSettle();
      await tester.tap(find.text('pi-attic'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      expect(find.byType(AddPiPage), findsNothing);
      expect(discovery.cancelled, [0]);
      expect(repo.pis.last.name, 'pi-attic');
      expect(find.text('SAVED · 3'), findsOneWidget);
      expect(find.text('pi-attic'), findsOneWidget);
      expect(scanner.calls, 2);

      scanner.completeLast(const PresenceSeen({'CC:00'}));
      await tester.pumpAndSettle();
      expect(statusOfRow('pi-attic', 'Available'), findsOneWidget);
    });

    testWidgets('leaving Add Pi rescans once discovery has fully stopped', (
      tester,
    ) async {
      await pumpPage(tester);
      scanner.completeLast(const PresenceSeen({'AA:00'}));
      await tester.pumpAndSettle();
      discovery.stopGate = Completer<void>();

      await tester.tap(find.byType(FloatingActionButton));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      expect(find.byType(AddPiPage), findsNothing);
      expect(discovery.cancelled, [0]);
      // The discovery's stopScan hasn't finished: no presence scan yet.
      expect(scanner.calls, 1);

      discovery.stopGate!.complete();
      await tester.pump();
      expect(scanner.calls, 2);
      expect(find.text('SAVED · 2'), findsOneWidget);
      scanner.completeLast(const PresenceSeen({'BB:00'}));
      await tester.pumpAndSettle();
      expect(statusOfRow('pi-garage', 'Available'), findsOneWidget);
      expect(statusOfRow('pi-gateway', 'Not in range'), findsOneWidget);
    });

    testWidgets('R2 back while Add Pi is closing still shows the new Pi', (
      tester,
    ) async {
      await pumpPage(tester);
      scanner.completeLast(const PresenceSeen({}));
      await tester.pumpAndSettle();
      discovery.stopGate = Completer<void>();

      await tester.tap(find.byType(FloatingActionButton));
      await tester.pumpAndSettle();
      discovery.emit([nearC]);
      await tester.pumpAndSettle();
      await tester.tap(find.text('pi-attic'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(repo.pis, hasLength(3));

      // System back and the AppBar back button while the scan is stopping.
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      expect(find.byType(AddPiPage), findsOneWidget);
      expect(scanner.calls, 1);

      discovery.stopGate!.complete();
      await tester.pumpAndSettle();
      expect(find.byType(AddPiPage), findsNothing);
      expect(find.text('SAVED · 3'), findsOneWidget);
      expect(find.text('pi-attic'), findsOneWidget);
      expect(scanner.calls, 2);
    });

    testWidgets('after a save, discovery stops before the list rescans', (
      tester,
    ) async {
      await pumpPage(tester);
      scanner.completeLast(const PresenceSeen({}));
      await tester.pumpAndSettle();
      discovery.stopGate = Completer<void>();

      await tester.tap(find.byType(FloatingActionButton));
      await tester.pumpAndSettle();
      discovery.emit([nearC]);
      await tester.pumpAndSettle();
      await tester.tap(find.text('pi-attic'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      expect(repo.pis, hasLength(3));
      expect(discovery.cancelled, [0]);
      expect(scanner.calls, 1);

      discovery.stopGate!.complete();
      await tester.pumpAndSettle();
      expect(find.byType(AddPiPage), findsNothing);
      expect(scanner.calls, 2);
      expect(find.text('SAVED · 3'), findsOneWidget);
    });
  });

  group('AC3.4 scanner failure', () {
    const copy = {
      PresenceFailureReason.bluetoothOff: (
        'Bluetooth is off',
        'Turn it on to see which Pis are nearby.',
      ),
      PresenceFailureReason.permissionDenied: (
        'Bluetooth permission needed',
        'Allow Bluetooth access for this app in Settings to see which Pis '
            'are nearby.',
      ),
      PresenceFailureReason.locationOff: (
        'Location is off',
        'Turn on Location to see which Pis are nearby.',
      ),
      PresenceFailureReason.unsupported: (
        'Bluetooth LE not available',
        "This device can't detect nearby Pis.",
      ),
      PresenceFailureReason.unknown: ('Scan failed', 'Pull down to try again.'),
    };

    test('every failure reason has copy', () {
      expect(copy.keys.toSet(), PresenceFailureReason.values.toSet());
      for (final reason in PresenceFailureReason.values) {
        expect(ScannerFailureNotice.copyFor(reason), copy[reason]);
      }
    });

    for (final MapEntry(key: reason, value: (title, body)) in copy.entries) {
      testWidgets('$reason shows its notice', (tester) async {
        await pumpPage(tester);
        expect(find.byType(KeelNotice), findsNothing);

        scanner.completeLast(PresenceFailure(reason));
        await tester.pumpAndSettle();

        final notice = tester.widget<KeelNotice>(find.byType(KeelNotice));
        expect(notice.tone, KeelTone.warning);
        expect(find.text(title), findsOneWidget);
        expect(find.text(body), findsOneWidget);
        expect(statusOfRow('pi-gateway', 'Not in range'), findsOneWidget);
        expect(statusOfRow('pi-garage', 'Not in range'), findsOneWidget);
        expect(manageButton(), findsNothing);
      });
    }
  });

  group('large app bar', () {
    List<BoxShadow>? barShadow(WidgetTester tester) {
      final box = tester.widget<DecoratedBox>(
        find.byKey(KeelLargeSliverAppBar.backgroundKey),
      );
      return (box.decoration as BoxDecoration).boxShadow;
    }

    testWidgets('gains shadow-sm only when collapsed', (tester) async {
      await tester.binding.setSurfaceSize(const Size(400, 500));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final many = [
        for (var i = 0; i < 12; i++)
          Pi(id: 'p$i', name: 'pi-$i', bleId: 'ID:$i'),
      ];
      await pumpPage(tester, pis: many);
      scanner.completeLast(const PresenceSeen({}));
      await tester.pumpAndSettle();

      expect(barShadow(tester), isNull);

      await tester.drag(find.byType(CustomScrollView), const Offset(0, -400));
      await tester.pumpAndSettle();
      expect(barShadow(tester), KeelPalette.light.shadowSm);
      expect(barShadow(tester), isNotEmpty);

      // Back to the top; overscrolling may start a pull-to-refresh scan.
      await tester.drag(find.byType(CustomScrollView), const Offset(0, 800));
      await tester.pump(const Duration(seconds: 1));
      scanner.completeAllPending(const PresenceSeen({}));
      await tester.pumpAndSettle();
      expect(barShadow(tester), isNull);
    });
  });

  group('AC3.5 rescan', () {
    testWidgets('the Rescan button starts a new scan', (tester) async {
      await pumpPage(tester);
      scanner.completeLast(const PresenceSeen({}));
      await tester.pumpAndSettle();
      expect(scanner.calls, 1);

      await tester.tap(find.byTooltip('Rescan'));
      await tester.pump();
      expect(scanner.calls, 2);
      expect(find.text('Scanning'), findsNWidgets(2));

      scanner.completeLast(const PresenceSeen({'AA:00'}));
      await tester.pumpAndSettle();
      expect(statusOfRow('pi-gateway', 'Available'), findsOneWidget);
    });

    testWidgets('pull-to-refresh starts a new scan', (tester) async {
      await pumpPage(tester);
      scanner.completeLast(const PresenceSeen({}));
      await tester.pumpAndSettle();
      expect(scanner.calls, 1);

      await tester.fling(
        find.byType(CustomScrollView),
        const Offset(0, 400),
        1000,
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(scanner.calls, 2);

      scanner.completeLast(const PresenceSeen({'BB:00'}));
      await tester.pumpAndSettle();
      expect(statusOfRow('pi-garage', 'Available'), findsOneWidget);
    });

    testWidgets('pull-to-refresh also works on the empty state', (
      tester,
    ) async {
      await pumpPage(tester, pis: const []);
      expect(scanner.calls, 0);
      await tester.fling(find.text('No Pis yet'), const Offset(0, 400), 1000);
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(scanner.calls, 1);
      scanner.completeLast(const PresenceSeen({}));
      await tester.pumpAndSettle();
    });
  });
}
