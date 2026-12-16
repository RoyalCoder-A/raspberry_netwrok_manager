import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:raspberry_network_manager/design_system/design_system.dart';

double _maxRadius(ShapeBorder? shape) {
  if (shape == null) return 0;
  if (shape is RoundedRectangleBorder) {
    final r = shape.borderRadius.resolve(TextDirection.ltr);
    return [
      r.topLeft,
      r.topRight,
      r.bottomLeft,
      r.bottomRight,
    ].expand((r) => [r.x, r.y]).reduce((a, b) => a > b ? a : b);
  }
  if (shape is Border) return 0;
  fail('Unexpected shape ${shape.runtimeType}');
}

void main() {
  for (final entry in {
    'light': KeelTheme.light,
    'dark': KeelTheme.dark,
  }.entries) {
    group('${entry.key} theme', () {
      final theme = entry.value;
      final colors = entry.key == 'light' ? KeelColors.light : KeelColors.dark;

      test('carries KeelPalette with status and neutral tokens', () {
        final p = theme.extension<KeelPalette>();
        expect(p, isNotNull);
        expect(p!.success, colors.success);
        expect(p.successSoft, colors.successSoft);
        expect(p.warning, colors.warning);
        expect(p.warningSoft, colors.warningSoft);
        expect(p.danger, colors.danger);
        expect(p.dangerSoft, colors.dangerSoft);
        expect(p.signal, colors.signal);
        expect(p.signalSoft, colors.signalSoft);
        expect(p.line, colors.line);
        expect(p.lineStrong, colors.lineStrong);
        expect(p.surface2, colors.surface2);
        expect(p.inkMuted, colors.inkMuted);
      });

      test('maps colour scheme and scaffold', () {
        expect(theme.useMaterial3, isTrue);
        expect(theme.colorScheme.primary, colors.primary);
        expect(theme.colorScheme.onPrimary, colors.onPrimary);
        expect(theme.colorScheme.primaryContainer, colors.primarySoft);
        expect(theme.colorScheme.surface, colors.surface);
        expect(theme.colorScheme.error, colors.danger);
        expect(theme.scaffoldBackgroundColor, colors.bg);
        expect(theme.dividerTheme.color, colors.line);
        expect(theme.appBarTheme.backgroundColor, colors.surface);
        expect(theme.appBarTheme.scrolledUnderElevation, 0);
        expect(theme.appBarTheme.toolbarHeight, KeelSize.appBar);
      });

      test('FAB is square (≤4px corners) and sized 56', () {
        final fab = theme.floatingActionButtonTheme;
        expect(_maxRadius(fab.shape), lessThanOrEqualTo(KeelRadius.sm));
        expect(fab.sizeConstraints!.maxWidth, fab.sizeConstraints!.maxHeight);
        expect(fab.backgroundColor, colors.primary);
      });

      test('buttons are 2px corners and 44px tall', () {
        for (final style in [
          theme.filledButtonTheme.style!,
          theme.outlinedButtonTheme.style!,
          theme.textButtonTheme.style!,
          theme.elevatedButtonTheme.style!,
        ]) {
          expect(_maxRadius(style.shape!.resolve({})), KeelRadius.xs);
          expect(style.minimumSize!.resolve({})!.height, KeelSize.controlMd);
        }
      });

      test('no component radius exceeds 4px', () {
        final shapes = <ShapeBorder?>[
          theme.appBarTheme.shape,
          theme.cardTheme.shape,
          theme.dialogTheme.shape,
          theme.bottomSheetTheme.shape,
          theme.popupMenuTheme.shape,
          theme.snackBarTheme.shape,
          theme.chipTheme.shape,
          theme.checkboxTheme.shape,
          theme.listTileTheme.shape,
          theme.iconButtonTheme.style!.shape!.resolve({}),
        ];
        for (final s in shapes) {
          expect(_maxRadius(s), lessThanOrEqualTo(KeelRadius.sm), reason: '$s');
        }
      });

      test('page transitions use 200ms', () {
        final b = theme.pageTransitionsTheme.builders[TargetPlatform.android]!;
        expect(b.transitionDuration, KeelMotion.base);
      });
    });
  }

  test('KeelPalette lerp and copyWith', () {
    final mid = KeelPalette.light.lerp(KeelPalette.dark, 1);
    expect(mid.bg, KeelColors.dark.bg);
    final copy = KeelPalette.light.copyWith(success: const Color(0xFF000000));
    expect(copy.success, const Color(0xFF000000));
    expect(copy.danger, KeelColors.light.danger);
  });
}
