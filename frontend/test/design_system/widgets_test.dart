import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:raspberry_network_manager/design_system/design_system.dart';

Widget _wrap(Widget child, {ThemeData? theme}) {
  return MaterialApp(
    theme: theme ?? KeelTheme.light,
    home: Scaffold(body: child),
  );
}

Color? _dotColor(WidgetTester tester, Finder dot) {
  final container = tester.widget<Container>(
    find.descendant(of: dot, matching: find.byType(Container)).first,
  );
  final deco = container.decoration! as BoxDecoration;
  expect(deco.shape, BoxShape.circle);
  return deco.color;
}

void main() {
  group('KeelStatus', () {
    final palette = KeelPalette.light;
    final expected = <KeelTone, Color>{
      KeelTone.success: palette.success,
      KeelTone.warning: palette.warning,
      KeelTone.danger: palette.danger,
      KeelTone.signal: palette.signal,
      KeelTone.neutral: palette.inkMuted,
    };

    for (final e in expected.entries) {
      testWidgets('renders word and ${e.key.name} dot', (tester) async {
        await tester.pumpWidget(
          _wrap(KeelStatus(tone: e.key, label: 'Word ${e.key.name}')),
        );
        expect(find.text('Word ${e.key.name}'), findsOneWidget);
        final dot = find.byType(KeelStatusDot);
        expect(dot, findsOneWidget);
        expect(_dotColor(tester, dot), e.value);
        final size = tester.getSize(dot);
        expect(size, const Size(KeelSize.statusDot, KeelSize.statusDot));
      });
    }

    testWidgets('uses dark palette under dark theme', (tester) async {
      await tester.pumpWidget(
        _wrap(
          const KeelStatus(tone: KeelTone.success, label: 'Online'),
          theme: KeelTheme.dark,
        ),
      );
      expect(
        _dotColor(tester, find.byType(KeelStatusDot)),
        KeelColors.dark.success,
      );
    });
  });

  testWidgets('KeelBadge is 22px, uppercase, soft fill', (tester) async {
    await tester.pumpWidget(
      _wrap(
        const Center(
          child: KeelBadge(
            tone: KeelTone.warning,
            label: 'Weak',
            showDot: true,
          ),
        ),
      ),
    );
    expect(find.text('WEAK'), findsOneWidget);
    expect(tester.getSize(find.byType(KeelBadge)).height, KeelSize.badge);
    final box = tester.widget<Container>(
      find
          .descendant(
            of: find.byType(KeelBadge),
            matching: find.byType(Container),
          )
          .first,
    );
    expect(
      (box.decoration! as BoxDecoration).color,
      KeelColors.light.warningSoft,
    );
  });

  testWidgets('KeelNotice renders title and body on soft fill', (tester) async {
    await tester.pumpWidget(
      _wrap(
        const KeelNotice(
          tone: KeelTone.warning,
          title: 'Bluetooth is off.',
          body: 'Turn it on to see which Pis are nearby.',
        ),
      ),
    );
    expect(find.text('Bluetooth is off.'), findsOneWidget);
    expect(
      find.text('Turn it on to see which Pis are nearby.'),
      findsOneWidget,
    );
    expect(find.byIcon(Icons.warning_sharp), findsOneWidget);
    final title = tester.widget<Text>(find.text('Bluetooth is off.'));
    expect(title.style!.color, KeelColors.light.warning);
    final body = tester.widget<Text>(
      find.text('Turn it on to see which Pis are nearby.'),
    );
    expect(body.style!.color, KeelColors.light.ink);
  });

  group('KeelListRow', () {
    testWidgets('renders title, subtitle, trailing; ≥56px; tap works', (
      tester,
    ) async {
      var taps = 0;
      await tester.pumpWidget(
        _wrap(
          KeelList(
            children: [
              KeelListRow(
                leadIcon: Icons.dns_sharp,
                leadStatus: KeelTone.success,
                title: 'kitchen-pi',
                subtitle: const KeelStatus(
                  tone: KeelTone.success,
                  label: 'Available',
                ),
                trailing: TextButton(
                  onPressed: () {},
                  child: const Text('Manage'),
                ),
                onTap: () => taps++,
              ),
              const KeelListRow(leadIcon: Icons.dns_sharp, title: 'garage-pi'),
            ],
          ),
        ),
      );
      expect(find.text('kitchen-pi'), findsOneWidget);
      expect(find.text('Available'), findsOneWidget);
      expect(find.text('Manage'), findsOneWidget);
      expect(find.byIcon(Icons.dns_sharp), findsNWidgets(2));
      // Corner dot (lead) + subtitle dot.
      expect(find.byType(KeelStatusDot), findsNWidgets(2));
      // One divider between two rows, inset to the text column.
      final divider = tester.widget<Divider>(find.byType(Divider));
      expect(divider.indent, KeelSize.rowDividerInset);

      expect(
        tester.getSize(find.byType(KeelListRow).first).height,
        greaterThanOrEqualTo(KeelSize.listRow),
      );

      await tester.tap(find.text('kitchen-pi'));
      expect(taps, 1);
    });

    testWidgets('lead tile is 40×40 with ≤2px corners', (tester) async {
      await tester.pumpWidget(
        _wrap(const KeelListRow(leadIcon: Icons.dns_sharp, title: 'x')),
      );
      final tile = find
          .ancestor(
            of: find.byIcon(Icons.dns_sharp),
            matching: find.byType(DecoratedBox),
          )
          .first;
      expect(tester.getSize(tile), const Size(40, 40));
      final deco =
          tester.widget<DecoratedBox>(tile).decoration as BoxDecoration;
      expect(deco.borderRadius, KeelRadius.brXs);
      expect(deco.color, KeelColors.light.surface2);
    });
  });

  testWidgets('KeelOverline uppercases text', (tester) async {
    await tester.pumpWidget(_wrap(const KeelOverline('Saved · 2')));
    expect(find.text('SAVED · 2'), findsOneWidget);
  });
}
