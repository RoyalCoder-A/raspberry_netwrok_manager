import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:raspberry_network_manager/design_system/tokens.dart';

/// Parses `#rrggbb` or `rgba(r, g, b, a)` from keel-tokens.json.
Color parseCssColor(String v) {
  if (v.startsWith('#')) {
    return Color(int.parse('FF${v.substring(1)}', radix: 16));
  }
  final m = RegExp(r'rgba\(\s*(\d+),\s*(\d+),\s*(\d+),\s*([\d.]+)\s*\)')
      .firstMatch(v)!;
  return Color.fromRGBO(
    int.parse(m[1]!),
    int.parse(m[2]!),
    int.parse(m[3]!),
    double.parse(m[4]!),
  );
}

Map<String, Color> colorMap(KeelColorSet c) => {
  'navy-950': c.navy950,
  'navy-900': c.navy900,
  'navy-800': c.navy800,
  'navy-700': c.navy700,
  'navy-600': c.navy600,
  'navy-500': c.navy500,
  'navy-400': c.navy400,
  'navy-300': c.navy300,
  'navy-200': c.navy200,
  'navy-100': c.navy100,
  'bg': c.bg,
  'surface': c.surface,
  'surface-2': c.surface2,
  'line': c.line,
  'line-strong': c.lineStrong,
  'ink': c.ink,
  'ink-muted': c.inkMuted,
  'primary': c.primary,
  'primary-hover': c.primaryHover,
  'on-primary': c.onPrimary,
  'primary-soft': c.primarySoft,
  'on-primary-soft': c.onPrimarySoft,
  'signal': c.signal,
  'signal-soft': c.signalSoft,
  'success': c.success,
  'success-soft': c.successSoft,
  'warning': c.warning,
  'warning-soft': c.warningSoft,
  'danger': c.danger,
  'danger-soft': c.dangerSoft,
  'on-danger': c.onDanger,
  'focus': c.focus,
  'scrim': c.scrim,
};

const Map<String, TextStyle> textStyles = {
  'metric': KeelText.metric,
  'display': KeelText.display,
  'headline': KeelText.headline,
  'title': KeelText.title,
  'title-sm': KeelText.titleSm,
  'body-lg': KeelText.bodyLg,
  'body': KeelText.body,
  'body-sm': KeelText.bodySm,
  'label': KeelText.label,
  'overline': KeelText.overline,
  'data': KeelText.data,
  'data-sm': KeelText.dataSm,
};

void expectSameColor(Color actual, Color expected, String name) {
  expect(actual.toARGB32(), expected.toARGB32(), reason: name);
}

void main() {
  group('spot checks', () {
    test('colours', () {
      expect(KeelColors.light.primary, const Color(0xFF12285A));
      expect(KeelColors.dark.bg, const Color(0xFF060B16));
      expect(KeelColors.dark.primary, const Color(0xFF8DB0F2));
      expect(KeelColors.light.success, const Color(0xFF0F7A4A));
      expect(KeelNavy.n800, const Color(0xFF12285A));
    });

    test('space, size, radius, motion', () {
      expect(KeelSpace.s4, 16);
      expect(KeelSpace.s16, 64);
      expect(KeelSize.listRow, 56);
      expect(KeelSize.controlMd, 44);
      expect(KeelRadius.xs, 2);
      expect(KeelRadius.sm, 4);
      expect(KeelMotion.base, const Duration(milliseconds: 200));
      expect(KeelMotion.easeSharp, const Cubic(0.2, 0, 0, 1));
    });

    test('type', () {
      expect(KeelText.title.fontFamily, 'Chakra Petch');
      expect(KeelText.title.fontSize, 20);
      expect(KeelText.title.height! * 20, closeTo(24, 1e-9));
      expect(
        KeelText.data.fontFeatures,
        contains(const FontFeature.tabularFigures()),
      );
      expect(KeelText.body.fontFeatures, isNull);
    });
  });

  // Full comparison against the design source (monorepo: ../design).
  final tokensFile = File('../design/tokens/keel-tokens.json');
  group(
    'matches design/tokens/keel-tokens.json',
    () {
      late final Map<String, dynamic> json =
          jsonDecode(tokensFile.readAsStringSync()) as Map<String, dynamic>;

      for (final theme in ['light', 'dark']) {
        test('$theme colours', () {
          final src = (json['color'] as Map)[theme] as Map<String, dynamic>;
          final dart = colorMap(
            theme == 'light' ? KeelColors.light : KeelColors.dark,
          );
          expect(dart.keys.toSet(), src.keys.toSet());
          for (final e in src.entries) {
            expectSameColor(
              dart[e.key]!,
              parseCssColor(e.value as String),
              '$theme.${e.key}',
            );
          }
        });
      }

      test('space', () {
        final dart = {
          '1': KeelSpace.s1,
          '2': KeelSpace.s2,
          '3': KeelSpace.s3,
          '4': KeelSpace.s4,
          '5': KeelSpace.s5,
          '6': KeelSpace.s6,
          '8': KeelSpace.s8,
          '10': KeelSpace.s10,
          '12': KeelSpace.s12,
          '16': KeelSpace.s16,
        };
        final src = json['space'] as Map<String, dynamic>;
        expect(dart.keys.toSet(), src.keys.toSet());
        src.forEach(
          (k, v) => expect(dart[k], (v as num).toDouble(), reason: 'space-$k'),
        );
      });

      test('radius', () {
        final src = json['radius'] as Map<String, dynamic>;
        expect(KeelRadius.none, src['none']);
        expect(KeelRadius.xs, src['xs']);
        expect(KeelRadius.sm, src['sm']);
        expect(src['round'], '50%'); // status dots use BoxShape.circle
      });

      test('size', () {
        final dart = {
          'control-sm': KeelSize.controlSm,
          'control-md': KeelSize.controlMd,
          'control-lg': KeelSize.controlLg,
          'app-bar': KeelSize.appBar,
          'tab-bar': KeelSize.tabBar,
          'list-row': KeelSize.listRow,
          'icon-md': KeelSize.iconMd,
          'icon-sm': KeelSize.iconSm,
        };
        final src = json['size'] as Map<String, dynamic>;
        expect(dart.keys.toSet(), src.keys.toSet());
        src.forEach(
          (k, v) => expect(dart[k], (v as num).toDouble(), reason: k),
        );
      });

      test('border', () {
        final src = json['border'] as Map<String, dynamic>;
        expect(KeelBorder.hairline, src['hairline']);
        expect(KeelBorder.strong, src['strong']);
      });

      test('motion', () {
        final src = json['motion'] as Map<String, dynamic>;
        expect(KeelMotion.fast.inMilliseconds, src['durationFast']);
        expect(KeelMotion.base.inMilliseconds, src['durationBase']);
        final e = (src['easing'] as List).cast<num>();
        const c = KeelMotion.easeSharp as Cubic;
        expect([c.a, c.b, c.c, c.d], e.map((n) => n.toDouble()).toList());
      });

      test('font families', () {
        final src = (json['font'] as Map)['family'] as Map<String, dynamic>;
        expect(KeelFonts.display, src['display']);
        expect(KeelFonts.sans, src['sans']);
        expect(KeelFonts.mono, src['mono']);
      });

      test('text styles', () {
        final src = (json['font'] as Map)['style'] as Map<String, dynamic>;
        final families =
            (json['font'] as Map)['family'] as Map<String, dynamic>;
        expect(textStyles.keys.toSet(), src.keys.toSet());
        for (final e in src.entries) {
          final s = e.value as Map<String, dynamic>;
          final t = textStyles[e.key]!;
          final size = (s['size'] as num).toDouble();
          expect(
            t.fontFamily,
            families[s['family']],
            reason: '${e.key} family',
          );
          expect(t.fontSize, size, reason: '${e.key} size');
          expect(
            t.height! * size,
            closeTo((s['lineHeight'] as num).toDouble(), 1e-9),
            reason: '${e.key} lineHeight',
          );
          expect(t.fontWeight!.value, s['weight'], reason: '${e.key} weight');
          expect(
            t.letterSpacing,
            (s['letterSpacing'] as num).toDouble(),
            reason: '${e.key} letterSpacing',
          );
        }
      });
    },
    skip: tokensFile.existsSync()
        ? false
        : 'design/ not found next to frontend/',
  );
}
