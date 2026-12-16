import 'package:material_ui/material_ui.dart';

import 'tokens.dart';

/// Keel tokens that Material's [ColorScheme] has no slot for (status colours,
/// hairlines, `surface-2`, `ink-muted`, shadows…). Read with
/// [KeelPalette.of].
@immutable
class KeelPalette extends ThemeExtension<KeelPalette> {
  const KeelPalette({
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
    required this.success,
    required this.successSoft,
    required this.warning,
    required this.warningSoft,
    required this.danger,
    required this.dangerSoft,
    required this.onDanger,
    required this.signal,
    required this.signalSoft,
    required this.focus,
    required this.scrim,
    required this.navy800,
    required this.navy700,
    required this.shadowSm,
    required this.shadowMd,
    required this.shadowLg,
    required this.shadowHard,
  });

  factory KeelPalette.fromColors(
    KeelColorSet c, {
    required List<BoxShadow> shadowSm,
    required List<BoxShadow> shadowMd,
    required List<BoxShadow> shadowLg,
    required List<BoxShadow> shadowHard,
  }) {
    return KeelPalette(
      bg: c.bg,
      surface: c.surface,
      surface2: c.surface2,
      line: c.line,
      lineStrong: c.lineStrong,
      ink: c.ink,
      inkMuted: c.inkMuted,
      primary: c.primary,
      primaryHover: c.primaryHover,
      onPrimary: c.onPrimary,
      primarySoft: c.primarySoft,
      onPrimarySoft: c.onPrimarySoft,
      success: c.success,
      successSoft: c.successSoft,
      warning: c.warning,
      warningSoft: c.warningSoft,
      danger: c.danger,
      dangerSoft: c.dangerSoft,
      onDanger: c.onDanger,
      signal: c.signal,
      signalSoft: c.signalSoft,
      focus: c.focus,
      scrim: c.scrim,
      navy800: c.navy800,
      navy700: c.navy700,
      shadowSm: shadowSm,
      shadowMd: shadowMd,
      shadowLg: shadowLg,
      shadowHard: shadowHard,
    );
  }

  static final KeelPalette light = KeelPalette.fromColors(
    KeelColors.light,
    shadowSm: KeelShadows.smLight,
    shadowMd: KeelShadows.mdLight,
    shadowLg: KeelShadows.lgLight,
    shadowHard: KeelShadows.hardLight,
  );

  static final KeelPalette dark = KeelPalette.fromColors(
    KeelColors.dark,
    shadowSm: KeelShadows.smDark,
    shadowMd: KeelShadows.mdDark,
    shadowLg: KeelShadows.lgDark,
    shadowHard: KeelShadows.hardDark,
  );

  /// The palette of the nearest [Theme]. Falls back to the palette matching
  /// the theme's brightness if the extension is missing.
  static KeelPalette of(BuildContext context) {
    final theme = Theme.of(context);
    return theme.extension<KeelPalette>() ??
        (theme.brightness == Brightness.dark ? dark : light);
  }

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
  final Color success;
  final Color successSoft;
  final Color warning;
  final Color warningSoft;
  final Color danger;
  final Color dangerSoft;
  final Color onDanger;
  final Color signal;
  final Color signalSoft;
  final Color focus;
  final Color scrim;
  final Color navy800;
  final Color navy700;
  final List<BoxShadow> shadowSm;
  final List<BoxShadow> shadowMd;
  final List<BoxShadow> shadowLg;
  final List<BoxShadow> shadowHard;

  @override
  KeelPalette copyWith({
    Color? bg,
    Color? surface,
    Color? surface2,
    Color? line,
    Color? lineStrong,
    Color? ink,
    Color? inkMuted,
    Color? primary,
    Color? primaryHover,
    Color? onPrimary,
    Color? primarySoft,
    Color? onPrimarySoft,
    Color? success,
    Color? successSoft,
    Color? warning,
    Color? warningSoft,
    Color? danger,
    Color? dangerSoft,
    Color? onDanger,
    Color? signal,
    Color? signalSoft,
    Color? focus,
    Color? scrim,
    Color? navy800,
    Color? navy700,
    List<BoxShadow>? shadowSm,
    List<BoxShadow>? shadowMd,
    List<BoxShadow>? shadowLg,
    List<BoxShadow>? shadowHard,
  }) {
    return KeelPalette(
      bg: bg ?? this.bg,
      surface: surface ?? this.surface,
      surface2: surface2 ?? this.surface2,
      line: line ?? this.line,
      lineStrong: lineStrong ?? this.lineStrong,
      ink: ink ?? this.ink,
      inkMuted: inkMuted ?? this.inkMuted,
      primary: primary ?? this.primary,
      primaryHover: primaryHover ?? this.primaryHover,
      onPrimary: onPrimary ?? this.onPrimary,
      primarySoft: primarySoft ?? this.primarySoft,
      onPrimarySoft: onPrimarySoft ?? this.onPrimarySoft,
      success: success ?? this.success,
      successSoft: successSoft ?? this.successSoft,
      warning: warning ?? this.warning,
      warningSoft: warningSoft ?? this.warningSoft,
      danger: danger ?? this.danger,
      dangerSoft: dangerSoft ?? this.dangerSoft,
      onDanger: onDanger ?? this.onDanger,
      signal: signal ?? this.signal,
      signalSoft: signalSoft ?? this.signalSoft,
      focus: focus ?? this.focus,
      scrim: scrim ?? this.scrim,
      navy800: navy800 ?? this.navy800,
      navy700: navy700 ?? this.navy700,
      shadowSm: shadowSm ?? this.shadowSm,
      shadowMd: shadowMd ?? this.shadowMd,
      shadowLg: shadowLg ?? this.shadowLg,
      shadowHard: shadowHard ?? this.shadowHard,
    );
  }

  @override
  KeelPalette lerp(covariant ThemeExtension<KeelPalette>? other, double t) {
    if (other is! KeelPalette) return this;
    Color c(Color a, Color b) => Color.lerp(a, b, t)!;
    List<BoxShadow> s(List<BoxShadow> a, List<BoxShadow> b) =>
        BoxShadow.lerpList(a, b, t) ?? b;
    return KeelPalette(
      bg: c(bg, other.bg),
      surface: c(surface, other.surface),
      surface2: c(surface2, other.surface2),
      line: c(line, other.line),
      lineStrong: c(lineStrong, other.lineStrong),
      ink: c(ink, other.ink),
      inkMuted: c(inkMuted, other.inkMuted),
      primary: c(primary, other.primary),
      primaryHover: c(primaryHover, other.primaryHover),
      onPrimary: c(onPrimary, other.onPrimary),
      primarySoft: c(primarySoft, other.primarySoft),
      onPrimarySoft: c(onPrimarySoft, other.onPrimarySoft),
      success: c(success, other.success),
      successSoft: c(successSoft, other.successSoft),
      warning: c(warning, other.warning),
      warningSoft: c(warningSoft, other.warningSoft),
      danger: c(danger, other.danger),
      dangerSoft: c(dangerSoft, other.dangerSoft),
      onDanger: c(onDanger, other.onDanger),
      signal: c(signal, other.signal),
      signalSoft: c(signalSoft, other.signalSoft),
      focus: c(focus, other.focus),
      scrim: c(scrim, other.scrim),
      navy800: c(navy800, other.navy800),
      navy700: c(navy700, other.navy700),
      shadowSm: s(shadowSm, other.shadowSm),
      shadowMd: s(shadowMd, other.shadowMd),
      shadowLg: s(shadowLg, other.shadowLg),
      shadowHard: s(shadowHard, other.shadowHard),
    );
  }
}

/// Opacity Keel uses for disabled controls ("40% opacity, never a different
/// colour").
const double kKeelDisabledOpacity = 0.4;

/// Size variants for Keel buttons. Merge onto any button:
/// `FilledButton.tonal(style: KeelButtonSize.small, …)`.
abstract final class KeelButtonSize {
  /// `kl-btn-sm`: 32px tall, 12px side padding, 13px label.
  static final ButtonStyle small = ButtonStyle(
    minimumSize: const WidgetStatePropertyAll(
      Size(KeelSize.controlSm, KeelSize.controlSm),
    ),
    padding: const WidgetStatePropertyAll(
      EdgeInsets.symmetric(horizontal: KeelSpace.s3),
    ),
    textStyle: WidgetStatePropertyAll(KeelText.label.copyWith(fontSize: 13)),
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    visualDensity: VisualDensity.standard,
  );

  /// `kl-btn-lg`: 52px tall, 24px side padding, 15px label.
  static final ButtonStyle large = ButtonStyle(
    minimumSize: const WidgetStatePropertyAll(
      Size(KeelSize.controlLg, KeelSize.controlLg),
    ),
    padding: const WidgetStatePropertyAll(
      EdgeInsets.symmetric(horizontal: KeelSpace.s6),
    ),
    textStyle: WidgetStatePropertyAll(KeelText.label.copyWith(fontSize: 15)),
  );
}

/// Keel page transition: a short fade + 4% slide, 200ms, `ease-sharp`.
/// Honours "reduce motion" by not animating.
class KeelPageTransitionsBuilder extends PageTransitionsBuilder {
  const KeelPageTransitionsBuilder();

  static final Animatable<Offset> _slide = Tween<Offset>(
    begin: const Offset(0.04, 0),
    end: Offset.zero,
  ).chain(CurveTween(curve: KeelMotion.easeSharp));
  static final Animatable<double> _fade = CurveTween(
    curve: KeelMotion.easeSharp,
  );

  @override
  Duration get transitionDuration => KeelMotion.base;

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    if (MediaQuery.maybeDisableAnimationsOf(context) ?? false) return child;
    return FadeTransition(
      opacity: animation.drive(_fade),
      child: SlideTransition(position: animation.drive(_slide), child: child),
    );
  }
}

/// Light and dark Keel [ThemeData].
abstract final class KeelTheme {
  static final ThemeData light = _build(
    Brightness.light,
    KeelColors.light,
    KeelPalette.light,
    inversePrimary: KeelNavy.n300,
  );

  static final ThemeData dark = _build(
    Brightness.dark,
    KeelColors.dark,
    KeelPalette.dark,
    inversePrimary: KeelNavy.n700,
  );

  static const OutlinedBorder _sharp = RoundedRectangleBorder(
    borderRadius: KeelRadius.brXs,
  );

  static TextTheme _textTheme(Color ink) {
    return TextTheme(
      displayLarge: KeelText.metric,
      displayMedium: KeelText.display,
      displaySmall: KeelText.headline,
      headlineLarge: KeelText.display,
      headlineMedium: KeelText.headline,
      headlineSmall: KeelText.title,
      titleLarge: KeelText.title,
      titleMedium: KeelText.titleSm,
      titleSmall: KeelText.label,
      bodyLarge: KeelText.bodyLg,
      bodyMedium: KeelText.body,
      bodySmall: KeelText.bodySm,
      labelLarge: KeelText.label,
      labelMedium: KeelText.label.copyWith(fontSize: 13),
      labelSmall: KeelText.overline,
    ).apply(bodyColor: ink, displayColor: ink, decorationColor: ink);
  }

  static Color _fade(Color c) =>
      c.withValues(alpha: c.a * kKeelDisabledOpacity);

  static ThemeData _build(
    Brightness brightness,
    KeelColorSet c,
    KeelPalette palette, {
    required Color inversePrimary,
  }) {
    final scheme = ColorScheme(
      brightness: brightness,
      primary: c.primary,
      onPrimary: c.onPrimary,
      primaryContainer: c.primarySoft,
      onPrimaryContainer: c.onPrimarySoft,
      // Keel has a single brand colour; tonal (secondary container) = primary-soft.
      secondary: c.primary,
      onSecondary: c.onPrimary,
      secondaryContainer: c.primarySoft,
      onSecondaryContainer: c.onPrimarySoft,
      tertiary: c.signal,
      onTertiary: c.surface,
      tertiaryContainer: c.signalSoft,
      onTertiaryContainer: c.signal,
      error: c.danger,
      onError: c.onDanger,
      errorContainer: c.dangerSoft,
      onErrorContainer: c.danger,
      surface: c.surface,
      onSurface: c.ink,
      onSurfaceVariant: c.inkMuted,
      surfaceDim: c.bg,
      surfaceBright: c.surface,
      surfaceContainerLowest: c.surface,
      surfaceContainerLow: c.surface,
      surfaceContainer: c.surface2,
      surfaceContainerHigh: c.surface2,
      surfaceContainerHighest: c.surface2,
      outline: c.lineStrong,
      outlineVariant: c.line,
      shadow: const Color(0xFF000000),
      scrim: c.scrim,
      inverseSurface: c.ink,
      onInverseSurface: c.bg,
      inversePrimary: inversePrimary,
      surfaceTint: const Color(0x00000000),
    );

    final textTheme = _textTheme(c.ink);
    final label = KeelText.label;

    // Shared geometry for all text buttons: 44px, 2px corners, 20px padding.
    final baseButton = ButtonStyle(
      minimumSize: const WidgetStatePropertyAll(Size(64, KeelSize.controlMd)),
      padding: const WidgetStatePropertyAll(
        EdgeInsets.symmetric(horizontal: KeelSpace.s5),
      ),
      shape: const WidgetStatePropertyAll(_sharp),
      textStyle: WidgetStatePropertyAll(label),
      elevation: const WidgetStatePropertyAll(0),
      shadowColor: const WidgetStatePropertyAll(Color(0x00000000)),
      surfaceTintColor: const WidgetStatePropertyAll(Color(0x00000000)),
      animationDuration: KeelMotion.fast,
      visualDensity: VisualDensity.standard,
    );

    // Filled / FilledButton.tonal: enabled colours come from the scheme
    // (primary / secondaryContainer). Only the disabled state is themed, so
    // `.tonal` keeps its primary-soft fill.
    final filled = baseButton.copyWith(
      backgroundColor: WidgetStateProperty.resolveWith(
        (s) => s.contains(WidgetState.disabled) ? _fade(c.primary) : null,
      ),
      foregroundColor: WidgetStateProperty.resolveWith(
        (s) => s.contains(WidgetState.disabled) ? c.onPrimary : null,
      ),
    );

    // Elevated = primary without elevation (Keel has no raised buttons).
    final elevated = baseButton.copyWith(
      backgroundColor: WidgetStateProperty.resolveWith((s) {
        if (s.contains(WidgetState.disabled)) return _fade(c.primary);
        if (s.contains(WidgetState.pressed) ||
            s.contains(WidgetState.hovered)) {
          return c.primaryHover;
        }
        return c.primary;
      }),
      foregroundColor: WidgetStatePropertyAll(c.onPrimary),
      overlayColor: const WidgetStatePropertyAll(Color(0x00000000)),
    );

    // Outlined = Keel "secondary": ink text, 1px line-strong edge.
    final outlined = baseButton.copyWith(
      foregroundColor: WidgetStateProperty.resolveWith(
        (s) => s.contains(WidgetState.disabled) ? _fade(c.ink) : c.ink,
      ),
      side: WidgetStateProperty.resolveWith(
        (s) => BorderSide(
          color: s.contains(WidgetState.disabled)
              ? _fade(c.lineStrong)
              : c.lineStrong,
          width: KeelBorder.hairline,
        ),
      ),
      overlayColor: WidgetStateProperty.resolveWith(
        (s) =>
            s.contains(WidgetState.pressed) || s.contains(WidgetState.hovered)
            ? c.surface2
            : null,
      ),
    );

    // Text = Keel "ghost": primary text, primary-soft on press/hover.
    final text = baseButton.copyWith(
      padding: const WidgetStatePropertyAll(
        EdgeInsets.symmetric(horizontal: KeelSpace.s3),
      ),
      foregroundColor: WidgetStateProperty.resolveWith(
        (s) => s.contains(WidgetState.disabled) ? _fade(c.primary) : c.primary,
      ),
      overlayColor: WidgetStateProperty.resolveWith(
        (s) =>
            s.contains(WidgetState.pressed) || s.contains(WidgetState.hovered)
            ? c.primarySoft
            : null,
      ),
    );

    final iconButton = ButtonStyle(
      minimumSize: const WidgetStatePropertyAll(
        Size(KeelSize.controlMd, KeelSize.controlMd),
      ),
      iconSize: const WidgetStatePropertyAll(KeelSize.iconMd),
      shape: const WidgetStatePropertyAll(_sharp),
      foregroundColor: WidgetStateProperty.resolveWith(
        (s) => s.contains(WidgetState.disabled) ? _fade(c.ink) : c.ink,
      ),
      overlayColor: WidgetStateProperty.resolveWith(
        (s) =>
            s.contains(WidgetState.pressed) || s.contains(WidgetState.hovered)
            ? c.surface2
            : null,
      ),
    );

    final hairline = BorderSide(color: c.line, width: KeelBorder.hairline);

    return ThemeData(
      useMaterial3: true,
      brightness: brightness,
      colorScheme: scheme,
      fontFamily: KeelFonts.sans,
      textTheme: textTheme,
      primaryTextTheme: _textTheme(c.onPrimary),
      scaffoldBackgroundColor: c.bg,
      canvasColor: c.bg,
      cardColor: c.surface,
      dividerColor: c.line,
      disabledColor: _fade(c.ink),
      hintColor: c.inkMuted,
      focusColor: c.focus.withValues(alpha: 0.16),
      hoverColor: c.surface2,
      highlightColor: c.surface2,
      splashColor: const Color(0x00000000),
      splashFactory: NoSplash.splashFactory,
      shadowColor: const Color(0xFF000000),
      visualDensity: VisualDensity.standard,
      materialTapTargetSize: MaterialTapTargetSize.padded,
      iconTheme: IconThemeData(color: c.ink, size: KeelSize.iconMd),
      primaryIconTheme: IconThemeData(
        color: c.onPrimary,
        size: KeelSize.iconMd,
      ),
      extensions: <ThemeExtension<dynamic>>[palette],
      pageTransitionsTheme: const PageTransitionsTheme(
        builders: <TargetPlatform, PageTransitionsBuilder>{
          TargetPlatform.android: KeelPageTransitionsBuilder(),
          TargetPlatform.fuchsia: KeelPageTransitionsBuilder(),
          TargetPlatform.linux: KeelPageTransitionsBuilder(),
          TargetPlatform.windows: KeelPageTransitionsBuilder(),
          TargetPlatform.macOS: KeelPageTransitionsBuilder(),
          // iOS is left out on purpose: PageTransitionsTheme falls back to the
          // Cupertino builder there, which keeps the native swipe-back gesture.
        },
      ),
      appBarTheme: AppBarThemeData(
        backgroundColor: c.surface,
        foregroundColor: c.ink,
        elevation: 0,
        scrolledUnderElevation: 0,
        surfaceTintColor: const Color(0x00000000),
        shadowColor: const Color(0x00000000),
        shape: Border(bottom: hairline),
        toolbarHeight: KeelSize.appBar,
        centerTitle: false,
        titleSpacing: KeelSpace.s2,
        titleTextStyle: KeelText.title.copyWith(color: c.ink),
        toolbarTextStyle: KeelText.body.copyWith(color: c.ink),
        iconTheme: IconThemeData(color: c.ink, size: KeelSize.iconMd),
        actionsIconTheme: IconThemeData(color: c.ink, size: KeelSize.iconMd),
      ),
      dividerTheme: DividerThemeData(
        color: c.line,
        thickness: KeelBorder.hairline,
        space: KeelBorder.hairline,
      ),
      filledButtonTheme: FilledButtonThemeData(style: filled),
      elevatedButtonTheme: ElevatedButtonThemeData(style: elevated),
      outlinedButtonTheme: OutlinedButtonThemeData(style: outlined),
      textButtonTheme: TextButtonThemeData(style: text),
      iconButtonTheme: IconButtonThemeData(style: iconButton),
      floatingActionButtonTheme: FloatingActionButtonThemeData(
        backgroundColor: c.primary,
        foregroundColor: c.onPrimary,
        hoverColor: c.primaryHover,
        focusColor: c.primaryHover,
        splashColor: const Color(0x00000000),
        // Close to `shadow-md` (4px offset / 12px blur).
        elevation: 6,
        focusElevation: 6,
        hoverElevation: 8,
        highlightElevation: 8,
        disabledElevation: 0,
        shape: _sharp,
        iconSize: KeelSize.iconMd,
        sizeConstraints: const BoxConstraints.tightFor(
          width: KeelSize.fab,
          height: KeelSize.fab,
        ),
        smallSizeConstraints: const BoxConstraints.tightFor(
          width: KeelSize.controlMd,
          height: KeelSize.controlMd,
        ),
        largeSizeConstraints: const BoxConstraints.tightFor(
          width: 96,
          height: 96,
        ),
        extendedSizeConstraints: const BoxConstraints.tightFor(
          height: KeelSize.fab,
        ),
        extendedTextStyle: label,
      ),
      cardTheme: CardThemeData(
        color: c.surface,
        elevation: 0,
        margin: EdgeInsets.zero,
        surfaceTintColor: const Color(0x00000000),
        shape: RoundedRectangleBorder(
          borderRadius: KeelRadius.brXs,
          side: hairline,
        ),
      ),
      listTileTheme: ListTileThemeData(
        minTileHeight: KeelSize.listRow,
        contentPadding: const EdgeInsets.symmetric(horizontal: KeelSpace.s4),
        iconColor: c.ink,
        textColor: c.ink,
        titleTextStyle: KeelText.bodyLg.copyWith(color: c.ink),
        subtitleTextStyle: KeelText.bodySm.copyWith(color: c.inkMuted),
        selectedColor: c.ink,
        selectedTileColor: c.primarySoft,
        shape: const RoundedRectangleBorder(),
      ),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: c.ink,
        contentTextStyle: KeelText.body.copyWith(color: c.bg),
        actionTextColor: inversePrimary,
        behavior: SnackBarBehavior.floating,
        elevation: 6,
        shape: _sharp,
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: c.surface,
        surfaceTintColor: const Color(0x00000000),
        shape: const RoundedRectangleBorder(borderRadius: KeelRadius.brSm),
        titleTextStyle: KeelText.title.copyWith(color: c.ink),
        contentTextStyle: KeelText.body.copyWith(color: c.ink),
        barrierColor: c.scrim,
      ),
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: c.surface,
        surfaceTintColor: const Color(0x00000000),
        modalBarrierColor: c.scrim,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(
            top: Radius.circular(KeelRadius.sm),
          ),
        ),
      ),
      popupMenuTheme: PopupMenuThemeData(
        color: c.surface,
        surfaceTintColor: const Color(0x00000000),
        shape: RoundedRectangleBorder(
          borderRadius: KeelRadius.brXs,
          side: hairline,
        ),
        textStyle: KeelText.body.copyWith(color: c.ink),
      ),
      tooltipTheme: TooltipThemeData(
        decoration: BoxDecoration(color: c.ink, borderRadius: KeelRadius.brXs),
        textStyle: KeelText.bodySm.copyWith(color: c.bg),
      ),
      chipTheme: ChipThemeData(
        shape: const RoundedRectangleBorder(borderRadius: KeelRadius.brXs),
        side: BorderSide(color: c.lineStrong),
        labelStyle: label.copyWith(color: c.ink),
        backgroundColor: c.surface,
        selectedColor: c.primarySoft,
      ),
      checkboxTheme: CheckboxThemeData(
        shape: const RoundedRectangleBorder(borderRadius: KeelRadius.brXs),
        side: BorderSide(color: c.lineStrong, width: KeelBorder.strong),
      ),
      progressIndicatorTheme: ProgressIndicatorThemeData(
        color: c.primary,
        linearTrackColor: c.surface2,
        circularTrackColor: const Color(0x00000000),
      ),
      textSelectionTheme: TextSelectionThemeData(
        cursorColor: c.primary,
        selectionColor: c.primarySoft,
        selectionHandleColor: c.primary,
      ),
      inputDecorationTheme: InputDecorationThemeData(
        filled: true,
        fillColor: c.surface,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: KeelSpace.s3,
          vertical: KeelSpace.s3,
        ),
        labelStyle: KeelText.bodySm.copyWith(
          color: c.ink,
          fontWeight: FontWeight.w600,
        ),
        hintStyle: KeelText.body.copyWith(color: c.inkMuted),
        helperStyle: KeelText.bodySm.copyWith(color: c.inkMuted),
        errorStyle: KeelText.bodySm.copyWith(color: c.danger),
        border: OutlineInputBorder(
          borderRadius: KeelRadius.brXs,
          borderSide: BorderSide(color: c.lineStrong),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: KeelRadius.brXs,
          borderSide: BorderSide(color: c.lineStrong),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: KeelRadius.brXs,
          borderSide: BorderSide(color: c.primary, width: KeelBorder.strong),
        ),
        errorBorder: OutlineInputBorder(
          borderRadius: KeelRadius.brXs,
          borderSide: BorderSide(color: c.danger),
        ),
        focusedErrorBorder: OutlineInputBorder(
          borderRadius: KeelRadius.brXs,
          borderSide: BorderSide(color: c.danger, width: KeelBorder.strong),
        ),
        disabledBorder: OutlineInputBorder(
          borderRadius: KeelRadius.brXs,
          borderSide: BorderSide(color: c.line),
        ),
      ),
    );
  }
}
