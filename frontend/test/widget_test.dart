import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:raspberry_network_manager/ble/presence_scanner.dart';
import 'package:raspberry_network_manager/design_system/design_system.dart';
import 'package:raspberry_network_manager/features/pi_list/pi_list_page.dart';
import 'package:raspberry_network_manager/main.dart';

import 'features/fakes.dart';

void main() {
  testWidgets('App starts on the Pi list with the Keel theme', (tester) async {
    final scanner = FakePresenceScanner();
    await tester.pumpWidget(
      App(
        repository: FakePiRepository([piA]),
        scanner: scanner,
        discovery: FakePiDiscovery(),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(find.byType(PiListPage), findsOneWidget);
    expect(find.text('Pis'), findsOneWidget);
    expect(find.text('pi-gateway'), findsOneWidget);

    final app = tester.widget<MaterialApp>(find.byType(MaterialApp));
    expect(app.title, 'Pi Network Manager');
    expect(app.theme, same(KeelTheme.light));
    expect(app.darkTheme, same(KeelTheme.dark));
    expect(app.themeMode, ThemeMode.system);

    scanner.completeLast(const PresenceSeen({'AA:00'}));
    await tester.pumpAndSettle();
    expect(find.text('Available'), findsOneWidget);
  });
}
