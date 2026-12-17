import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:raspberry_network_manager/ble/pi_discovery.dart';
import 'package:raspberry_network_manager/ble/presence_scanner.dart';
import 'package:raspberry_network_manager/design_system/design_system.dart';
import 'package:raspberry_network_manager/features/add_pi/add_pi_page.dart';
import 'package:raspberry_network_manager/features/pi_list/pi_list_page.dart';
import 'package:raspberry_network_manager/models/pi.dart';

import 'fakes.dart';

void main() {
  late FakePiDiscovery discovery;
  late FakePiRepository repo;
  late List<Object?> popped;

  setUp(() {
    discovery = FakePiDiscovery();
    repo = FakePiRepository([piA, piB]);
    popped = [];
  });

  /// Pushes AddPiPage over a host page that records what it pops with.
  Future<void> pumpPage(WidgetTester tester, {ThemeData? theme}) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: theme ?? KeelTheme.light,
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: TextButton(
                onPressed: () async {
                  final pi = await Navigator.of(context).push<Pi>(
                    MaterialPageRoute(
                      builder: (_) =>
                          AddPiPage(repository: repo, discovery: discovery),
                    ),
                  );
                  popped.add(pi);
                },
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
  }

  Finder row(String name) =>
      find.ancestor(of: find.text(name), matching: find.byType(KeelListRow));

  Finder nameField() => find.descendant(
    of: find.byType(AlertDialog),
    matching: find.byType(TextField),
  );

  String fieldText(WidgetTester tester) =>
      tester.widget<TextField>(nameField()).controller!.text;

  /// Ends the scan: the first early close is restarted once, so close twice.
  Future<void> endScan(WidgetTester tester) async {
    await discovery.finish();
    await tester.pump();
    if (discovery.calls == 2) await discovery.finish();
    await tester.pumpAndSettle();
  }

  testWidgets('AC3.1 scans on open and lists Pis live with signal', (
    tester,
  ) async {
    await pumpPage(tester);
    expect(discovery.calls, 1);
    expect(find.text('Add Pi'), findsOneWidget);
    expect(find.text('NEARBY'), findsOneWidget);
    expect(find.text('Scanning'), findsOneWidget);
    expect(find.text('Looking for Pis nearby…'), findsOneWidget);

    discovery.emit([nearC]);
    await tester.pumpAndSettle();
    expect(row('pi-attic'), findsOneWidget);
    expect(find.text('Signal Good · -70 dBm'), findsOneWidget);

    discovery.emit([
      nearC,
      nearD,
      const DiscoveredPi(bleId: 'EE:00', name: '', rssi: -40),
    ]);
    await tester.pumpAndSettle();
    expect(find.text('Signal Weak · -85 dBm'), findsOneWidget);
    expect(find.text('Unnamed Pi'), findsOneWidget);
    expect(find.text('Signal Strong · -40 dBm'), findsOneWidget);
    expect(find.text('Looking for Pis nearby…'), findsNothing);
  });

  testWidgets('renders in the dark theme', (tester) async {
    await pumpPage(tester, theme: KeelTheme.dark);
    discovery.emit([nearA, nearC]);
    await tester.pumpAndSettle();
    expect(find.text('ADDED'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('AC3.2 saved Pis are marked Added and do nothing on tap', (
    tester,
  ) async {
    await pumpPage(tester);
    discovery.emit([nearA, nearC]);
    await tester.pumpAndSettle();

    expect(
      find.descendant(of: row('pi-gateway'), matching: find.text('ADDED')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: row('pi-attic'), matching: find.text('ADDED')),
      findsNothing,
    );
    expect(tester.widget<KeelListRow>(row('pi-gateway')).onTap, isNull);

    await tester.tap(find.text('pi-gateway'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('AC3.3 tapping a new Pi opens a prefilled name dialog', (
    tester,
  ) async {
    repo = FakePiRepository([
      piA,
      const Pi(id: 'c', name: 'pi-attic', bleId: 'X1'),
    ]);
    await pumpPage(tester);
    discovery.emit([nearC]);
    await tester.pumpAndSettle();

    await tester.tap(find.text('pi-attic'));
    await tester.pumpAndSettle();
    expect(find.text('Name this Pi'), findsOneWidget);
    expect(fieldText(tester), 'pi-attic 2');

    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.byType(AddPiPage), findsOneWidget);
    expect(repo.pis, hasLength(2));
  });

  testWidgets('AC3.4 Save is blocked with an inline error', (tester) async {
    await pumpPage(tester);
    discovery.emit([nearC]);
    await tester.pumpAndSettle();
    await tester.tap(find.text('pi-attic'));
    await tester.pumpAndSettle();

    Future<void> trySave(String name, String error) async {
      await tester.enterText(nameField(), name);
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(find.text(error), findsOneWidget);
      expect(find.byType(AlertDialog), findsOneWidget);
    }

    await trySave('   ', 'Enter a name.');
    await trySave('x' * 33, 'Use 32 characters or fewer.');
    await trySave(' PI-GARAGE ', 'Another Pi already has this name.');

    // Typing clears the error.
    await tester.enterText(nameField(), 'attic');
    await tester.pump();
    expect(find.text('Another Pi already has this name.'), findsNothing);
    expect(repo.pis, [piA, piB]);
  });

  testWidgets('AC3.5 Save stores the Pi and pops the page with it', (
    tester,
  ) async {
    await pumpPage(tester);
    discovery.emit([nearC]);
    await tester.pumpAndSettle();
    await tester.tap(find.text('pi-attic'));
    await tester.pumpAndSettle();

    await tester.enterText(nameField(), '  Attic Pi  ');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();

    expect(find.byType(AddPiPage), findsNothing);
    expect(repo.pis, hasLength(3));
    final saved = repo.pis.last;
    expect(saved.name, 'Attic Pi');
    expect(saved.bleId, 'CC:00');
    expect(saved.id, isNot(anyOf('a', 'b')));
    expect(popped, [saved]);
    expect(discovery.cancelled, [0]);
  });

  testWidgets('R1 the dialog cannot be dismissed while saving', (tester) async {
    await pumpPage(tester);
    discovery.emit([nearC]);
    await tester.pumpAndSettle();
    await tester.tap(find.text('pi-attic'));
    await tester.pumpAndSettle();

    // Not dismissible by tapping the barrier, even before saving.
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);

    repo.saveGate = Completer<void>();
    await tester.tap(find.text('Save'));
    await tester.pump();
    expect(
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, 'Save'))
          .onPressed,
      isNull,
    );

    // System back (Android) is blocked while the save runs.
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.byType(AddPiPage), findsOneWidget);

    repo.saveGate!.complete();
    await tester.pumpAndSettle();
    expect(find.byType(AddPiPage), findsNothing);
    expect(popped, [repo.pis.last]);
    expect(repo.pis.last.bleId, 'CC:00');
  });

  testWidgets('R2 while closing, row taps and rescans are ignored', (
    tester,
  ) async {
    await pumpPage(tester);
    discovery.emit([nearC, nearD]);
    await tester.pumpAndSettle();
    discovery.stopGate = Completer<void>();
    await tester.tap(find.text('pi-attic'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(find.byType(AddPiPage), findsOneWidget);
    expect(find.byType(AlertDialog), findsNothing);

    await tester.tap(find.text('pi-shed'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);

    await tester.tap(find.byTooltip('Rescan'));
    await tester.pumpAndSettle();
    await tester.fling(
      find.byType(CustomScrollView),
      const Offset(0, 400),
      1000,
    );
    await tester.pumpAndSettle();
    expect(discovery.calls, 1);

    discovery.stopGate!.complete();
    await tester.pumpAndSettle();
    expect(find.byType(AddPiPage), findsNothing);
    expect(popped, [repo.pis.last]);
    expect(repo.pis.last.bleId, 'CC:00');
  });

  testWidgets('AC3.5 a Pi saved meanwhile is not saved twice', (tester) async {
    await pumpPage(tester);
    discovery.emit([nearC]);
    await tester.pumpAndSettle();
    await tester.tap(find.text('pi-attic'));
    await tester.pumpAndSettle();

    repo.pis.add(const Pi(id: 'x', name: 'elsewhere', bleId: 'CC:00'));
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();

    expect(find.byType(AlertDialog), findsNothing);
    expect(find.byType(AddPiPage), findsOneWidget);
    expect(repo.pis.where((p) => p.bleId == 'CC:00'), hasLength(1));
    expect(
      find.descendant(of: row('pi-attic'), matching: find.text('ADDED')),
      findsOneWidget,
    );
  });

  group('AC3.6', () {
    for (final reason in PresenceFailureReason.values) {
      testWidgets('$reason shows the scanner failure notice', (tester) async {
        await pumpPage(tester);
        await discovery.fail(reason);
        await tester.pumpAndSettle();

        final notice = tester.widget<ScannerFailureNotice>(
          find.byType(ScannerFailureNotice),
        );
        expect(notice.reason, reason);
        expect(find.text(ScannerFailureNotice.copyFor(reason).$1), findsOne);
        expect(discovery.calls, 1);
      });
    }

    testWidgets('an empty scan shows No Pis found; Rescan scans again', (
      tester,
    ) async {
      await pumpPage(tester);
      await endScan(tester);
      expect(find.text('Scanning'), findsNothing);
      expect(find.text('No Pis found'), findsOneWidget);
      final calls = discovery.calls;

      await tester.tap(find.widgetWithText(FilledButton, 'Rescan'));
      await tester.pump();
      expect(discovery.calls, calls + 1);
      expect(find.text('No Pis found'), findsNothing);
      expect(find.text('Scanning'), findsOneWidget);

      discovery.emit([nearC]);
      await tester.pumpAndSettle();
      expect(row('pi-attic'), findsOneWidget);
    });

    testWidgets('the app bar Rescan action starts a new scan', (tester) async {
      await pumpPage(tester);
      discovery.emit([nearC]);
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('Rescan'));
      await tester.pump();
      expect(discovery.calls, 2);
      expect(discovery.cancelled, [0]);
      expect(find.text('pi-attic'), findsNothing);
    });

    testWidgets('leaving the page cancels the scan', (tester) async {
      await pumpPage(tester);
      discovery.emit([nearC]);
      await tester.pumpAndSettle();

      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      expect(find.byType(AddPiPage), findsNothing);
      expect(discovery.cancelled, [0]);
      expect(popped, [null]);
      expect(repo.pis, [piA, piB]);
    });
  });
}
