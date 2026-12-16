// Keel design tokens, ported 1:1 from `design/tokens/keel-tokens.json`.
//
// Keep these values in sync with the JSON. Do not use them for ad-hoc colours
// in feature code: read colours through `Theme.of(context)` / `KeelPalette`
// so light and dark themes both work.
import 'package:material_ui/material_ui.dart';

/// One theme's worth of Keel colour tokens (`color.light` / `color.dark`).
@immutable
class KeelColorSet {
  const KeelColorSet({
    required this.navy950,
    required this.navy900,
    required this.navy800,
    required this.navy700,
    required this.navy600,
    required this.navy500,
    required this.navy400,
    required this.navy300,
    required this.navy200,
    required this.navy100,
    required this.bg,
    required this.surface,
    required this.surface2,
    required this.line,
    required this.lineStrong,
    required this.ink,
    required this.inkMuted,
    required this.primary,
    required this.primaryHover,
    required this.onPrimary,
    required this.primarySoft,
    required this.onPrimarySoft,
    required this.signal,
    required this.signalSoft,
    required this.success,
    required this.successSoft,
    required this.warning,
    required this.warningSoft,
    required this.danger,
    required this.dangerSoft,
    required this.onDanger,
    required this.focus,
    required this.scrim,
  });

  final Color navy950;
  final Color navy900;
  final Color navy800;
  final Color navy700;
  final Color navy600;
  final Color navy500;
  final Color navy400;
  final Color navy300;
  final Color navy200;
  final Color navy100;
  final Color bg;
  final Color surface;
  final Color surface2;
  final Color line;
  final Color lineStrong;
  final Color ink;
  final Color inkMuted;
  final Color primary;
  final Color primaryHover;
  final Color onPrimary;
  final Color primarySoft;
  final Color onPrimarySoft;
  final Color signal;
  final Color signalSoft;
  final Color success;
  final Color successSoft;
  final Color warning;
  final Color warningSoft;
  final Color danger;
  final Color dangerSoft;
  final Color onDanger;
  final Color focus;
  final Color scrim;
}

/// Fixed navy scale (identical in both themes).
abstract final class KeelNavy {
  static const Color n950 = Color(0xFF050C1A);
  static const Color n900 = Color(0xFF0A1630);
  static const Color n800 = Color(0xFF12285A);
  static const Color n700 = Color(0xFF1C3A7E);
  static const Color n600 = Color(0xFF2448A0);
  static const Color n500 = Color(0xFF2B53AD);
  static const Color n400 = Color(0xFF4F76CC);
  static const Color n300 = Color(0xFF86A4E0);
  static const Color n200 = Color(0xFFBCCDEF);
  static const Color n100 = Color(0xFFE3EAF8);
}

abstract final class KeelColors {
  static const KeelColorSet light = KeelColorSet(
    navy950: KeelNavy.n950,
    navy900: KeelNavy.n900,
    navy800: KeelNavy.n800,
    navy700: KeelNavy.n700,
    navy600: KeelNavy.n600,
    navy500: KeelNavy.n500,
    navy400: KeelNavy.n400,
    navy300: KeelNavy.n300,
    navy200: KeelNavy.n200,
    navy100: KeelNavy.n100,
    bg: Color(0xFFF5F7FA),
    surface: Color(0xFFFFFFFF),
    surface2: Color(0xFFEBEEF3),
    line: Color(0xFFD7DCE5),
    lineStrong: Color(0xFF8590A3),
    ink: Color(0xFF0B1220),
    inkMuted: Color(0xFF4A5468),
    primary: Color(0xFF12285A),
    primaryHover: Color(0xFF1C3A7E),
    onPrimary: Color(0xFFFFFFFF),
    primarySoft: Color(0xFFE3EAF8),
    onPrimarySoft: Color(0xFF12285A),
    signal: Color(0xFF006F8C),
    signalSoft: Color(0xFFE0F3F7),
    success: Color(0xFF0F7A4A),
    successSoft: Color(0xFFE3F4EB),
    warning: Color(0xFF9A5B00),
    warningSoft: Color(0xFFFBF0DC),
    danger: Color(0xFFB4232F),
    dangerSoft: Color(0xFFFBE5E6),
    onDanger: Color(0xFFFFFFFF),
    focus: Color(0xFF2B53AD),
    // rgba(5, 12, 26, 0.56)
    scrim: Color.fromRGBO(5, 12, 26, 0.56),
  );

  static const KeelColorSet dark = KeelColorSet(
    navy950: KeelNavy.n950,
    navy900: KeelNavy.n900,
    navy800: KeelNavy.n800,
    navy700: KeelNavy.n700,
    navy600: KeelNavy.n600,
    navy500: KeelNavy.n500,
    navy400: KeelNavy.n400,
    navy300: KeelNavy.n300,
    navy200: KeelNavy.n200,
    navy100: KeelNavy.n100,
    bg: Color(0xFF060B16),
    surface: Color(0xFF0C1424),
    surface2: Color(0xFF121C30),
    line: Color(0xFF22304A),
    lineStrong: Color(0xFF5D6E8E),
    ink: Color(0xFFE8EDF6),
    inkMuted: Color(0xFF9AA6BC),
    primary: Color(0xFF8DB0F2),
    primaryHover: Color(0xFFA9C4F6),
    onPrimary: Color(0xFF07122A),
    primarySoft: Color(0xFF15264A),
    onPrimarySoft: Color(0xFFBCD0F7),
    signal: Color(0xFF3CCFE8),
    signalSoft: Color(0xFF0B2A33),
    success: Color(0xFF3DD68C),
    successSoft: Color(0xFF0E2A1F),
    warning: Color(0xFFF2B13D),
    warningSoft: Color(0xFF2E220C),
    danger: Color(0xFFFF7A7A),
    dangerSoft: Color(0xFF33141A),
    onDanger: Color(0xFF2A0A0E),
    focus: Color(0xFF8DB0F2),
    // rgba(0, 0, 0, 0.64)
    scrim: Color.fromRGBO(0, 0, 0, 0.64),
  );
}

/// 4px spacing grid (`space-*`).
abstract final class KeelSpace {
  static const double s1 = 4;
  static const double s2 = 8;
  static const double s3 = 12;
  static const double s4 = 16;
  static const double s5 = 20;
  static const double s6 = 24;
  static const double s8 = 32;
  static const double s10 = 40;
  static const double s12 = 48;
  static const double s16 = 64;
}

/// Corner radii (`radius-*`). Nothing in Keel is rounder than [sm] except
/// status dots, which use [BoxShape.circle] (`radius-round` = 50%).
abstract final class KeelRadius {
  static const double none = 0;
  static const double xs = 2;
  static const double sm = 4;

  static const BorderRadius brNone = BorderRadius.zero;
  static const BorderRadius brXs = BorderRadius.all(Radius.circular(xs));
  static const BorderRadius brSm = BorderRadius.all(Radius.circular(sm));
}

/// Component sizes (`size.*`).
abstract final class KeelSize {
  static const double controlSm = 32;
  static const double controlMd = 44;
  static const double controlLg = 52;
  static const double appBar = 56;
  static const double tabBar = 64;
  static const double listRow = 56;
  static const double iconMd = 24;
  static const double iconSm = 20;

  /// Derived component sizes from `keel-components.css`.
  static const double fab = 56;
  static const double statusDot = 8;
  static const double badgeDot = 6;
  static const double badge = 22;
  static const double rowLead = 40;

  /// Divider inset for rows with a leading tile (`.kl-row + .kl-row::before`).
  static const double rowDividerInset = 68;
}

/// Border widths (`border.*`).
abstract final class KeelBorder {
  static const double hairline = 1;
  static const double strong = 2;
}

/// Motion tokens (`motion.*`).
abstract final class KeelMotion {
  static const Duration fast = Duration(milliseconds: 120);
  static const Duration base = Duration(milliseconds: 200);

  /// `cubic-bezier(0.2, 0, 0, 1)`: fast out, hard stop, no overshoot.
  static const Curve easeSharp = Cubic(0.2, 0, 0, 1);
}

/// Shadows (`shadow.*`) as Flutter [BoxShadow] lists.
abstract final class KeelShadows {
  static const List<BoxShadow> smLight = [
    BoxShadow(
      offset: Offset(0, 1),
      blurRadius: 2,
      color: Color.fromRGBO(11, 18, 32, 0.08),
    ),
  ];
  static const List<BoxShadow> mdLight = [
    BoxShadow(
      offset: Offset(0, 4),
      blurRadius: 12,
      color: Color.fromRGBO(11, 18, 32, 0.10),
    ),
    BoxShadow(
      offset: Offset(0, 1),
      blurRadius: 2,
      color: Color.fromRGBO(11, 18, 32, 0.08),
    ),
  ];
  static const List<BoxShadow> lgLight = [
    BoxShadow(
      offset: Offset(0, 16),
      blurRadius: 40,
      color: Color.fromRGBO(11, 18, 32, 0.20),
    ),
  ];
  static const List<BoxShadow> hardLight = [
    BoxShadow(offset: Offset(4, 4), color: Color(0xFF12285A)),
  ];

  static const List<BoxShadow> smDark = [
    BoxShadow(
      offset: Offset(0, 1),
      blurRadius: 2,
      color: Color.fromRGBO(0, 0, 0, 0.5),
    ),
  ];
  static const List<BoxShadow> mdDark = [
    BoxShadow(
      offset: Offset(0, 4),
      blurRadius: 12,
      color: Color.fromRGBO(0, 0, 0, 0.5),
    ),
    BoxShadow(spreadRadius: 1, color: Color.fromRGBO(141, 176, 242, 0.08)),
  ];
  static const List<BoxShadow> lgDark = [
    BoxShadow(
      offset: Offset(0, 16),
      blurRadius: 40,
      color: Color.fromRGBO(0, 0, 0, 0.6),
    ),
    BoxShadow(spreadRadius: 1, color: Color.fromRGBO(141, 176, 242, 0.10)),
  ];
  static const List<BoxShadow> hardDark = [
    BoxShadow(offset: Offset(4, 4), color: Color(0xFF2B53AD)),
  ];
}

/// Font families (`font.family.*`). Bundled from `assets/fonts/` via pubspec.
abstract final class KeelFonts {
  static const String display = 'Chakra Petch';
  static const String sans = 'IBM Plex Sans';
  static const String mono = 'IBM Plex Mono';
}

/// Type scale (`font.style.*`). Colour-less; the theme applies `ink`.
///
/// `height` is lineHeight / fontSize. Styles that use `tabular-nums` in
/// `keel-tokens.css` get [FontFeature.tabularFigures].
abstract final class KeelText {
  static const List<FontFeature> _tnum = [FontFeature.tabularFigures()];

  static const TextStyle metric = TextStyle(
    fontFamily: KeelFonts.display,
    fontSize: 48,
    height: 48 / 48,
    fontWeight: FontWeight.w500,
    letterSpacing: -0.5,
    fontFeatures: _tnum,
  );
  static const TextStyle display = TextStyle(
    fontFamily: KeelFonts.display,
    fontSize: 32,
    height: 36 / 32,
    fontWeight: FontWeight.w600,
    letterSpacing: -0.3,
    fontFeatures: _tnum,
  );
  static const TextStyle headline = TextStyle(
    fontFamily: KeelFonts.display,
    fontSize: 24,
    height: 28 / 24,
    fontWeight: FontWeight.w600,
    letterSpacing: -0.2,
    fontFeatures: _tnum,
  );
  static const TextStyle title = TextStyle(
    fontFamily: KeelFonts.display,
    fontSize: 20,
    height: 24 / 20,
    fontWeight: FontWeight.w600,
    letterSpacing: 0,
    fontFeatures: _tnum,
  );
  static const TextStyle titleSm = TextStyle(
    fontFamily: KeelFonts.sans,
    fontSize: 17,
    height: 22 / 17,
    fontWeight: FontWeight.w600,
    letterSpacing: 0,
  );
  static const TextStyle bodyLg = TextStyle(
    fontFamily: KeelFonts.sans,
    fontSize: 17,
    height: 24 / 17,
    fontWeight: FontWeight.w400,
    letterSpacing: 0,
  );
  static const TextStyle body = TextStyle(
    fontFamily: KeelFonts.sans,
    fontSize: 15,
    height: 22 / 15,
    fontWeight: FontWeight.w400,
    letterSpacing: 0,
  );
  static const TextStyle bodySm = TextStyle(
    fontFamily: KeelFonts.sans,
    fontSize: 13,
    height: 18 / 13,
    fontWeight: FontWeight.w400,
    letterSpacing: 0,
  );
  static const TextStyle label = TextStyle(
    fontFamily: KeelFonts.sans,
    fontSize: 14,
    height: 16 / 14,
    fontWeight: FontWeight.w600,
    letterSpacing: 0.2,
  );

  /// Uppercase: callers must upper-case the string (see `KeelOverline`).
  static const TextStyle overline = TextStyle(
    fontFamily: KeelFonts.sans,
    fontSize: 11,
    height: 14 / 11,
    fontWeight: FontWeight.w600,
    letterSpacing: 1.2,
  );
  static const TextStyle data = TextStyle(
    fontFamily: KeelFonts.mono,
    fontSize: 15,
    height: 20 / 15,
    fontWeight: FontWeight.w500,
    letterSpacing: 0,
    fontFeatures: _tnum,
  );
  static const TextStyle dataSm = TextStyle(
    fontFamily: KeelFonts.mono,
    fontSize: 12,
    height: 16 / 12,
    fontWeight: FontWeight.w400,
    letterSpacing: 0,
    fontFeatures: _tnum,
  );
}
