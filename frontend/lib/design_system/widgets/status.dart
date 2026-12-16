import 'package:material_ui/material_ui.dart';

import '../keel_theme.dart';
import '../tokens.dart';

/// Keel status meanings. The four colours are never decorative:
/// success = online/healthy, warning = degraded, danger = offline/error,
/// signal = live activity/info. [neutral] = no status.
enum KeelTone { success, warning, danger, signal, neutral }

extension KeelToneColors on KeelTone {
  /// The strong (text-safe) colour of this tone.
  Color strong(KeelPalette p) => switch (this) {
    KeelTone.success => p.success,
    KeelTone.warning => p.warning,
    KeelTone.danger => p.danger,
    KeelTone.signal => p.signal,
    KeelTone.neutral => p.inkMuted,
  };

  /// The soft fill of this tone.
  Color soft(KeelPalette p) => switch (this) {
    KeelTone.success => p.successSoft,
    KeelTone.warning => p.warningSoft,
    KeelTone.danger => p.dangerSoft,
    KeelTone.signal => p.signalSoft,
    KeelTone.neutral => p.surface2,
  };

  /// Text colour on the [soft] fill (badges). Neutral uses `ink`.
  Color onSoft(KeelPalette p) => this == KeelTone.neutral ? p.ink : strong(p);
}

/// 8px status dot (`kl-dot`) — the only round shape in Keel.
///
/// Always pair it with a word (see [KeelStatus]); colour alone never carries
/// meaning.
class KeelStatusDot extends StatelessWidget {
  const KeelStatusDot({
    super.key,
    required this.tone,
    this.size = KeelSize.statusDot,
    this.color,
    this.ringColor,
  });

  final KeelTone tone;
  final double size;

  /// Overrides the tone colour (badges use `currentColor`).
  final Color? color;

  /// Draws a 2px ring around the dot (used on a list row's lead tile corner).
  final Color? ringColor;

  @override
  Widget build(BuildContext context) {
    final p = KeelPalette.of(context);
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: color ?? tone.strong(p),
        border: ringColor == null
            ? null
            : Border.all(
                color: ringColor!,
                width: KeelBorder.strong,
                strokeAlign: BorderSide.strokeAlignOutside,
              ),
      ),
    );
  }
}

/// Dot + word (`kl-status`), `body-sm`, `ink` text.
class KeelStatus extends StatelessWidget {
  const KeelStatus({super.key, required this.tone, required this.label});

  final KeelTone tone;
  final String label;

  @override
  Widget build(BuildContext context) {
    final p = KeelPalette.of(context);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        KeelStatusDot(tone: tone),
        const SizedBox(width: KeelSpace.s2),
        Flexible(
          child: Text(
            label,
            style: KeelText.bodySm.copyWith(color: p.ink),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    );
  }
}

/// 22px uppercase badge (`kl-badge`): soft fill, strong text, 2px corners.
class KeelBadge extends StatelessWidget {
  const KeelBadge({
    super.key,
    required this.tone,
    required this.label,
    this.showDot = false,
  });

  final KeelTone tone;
  final String label;
  final bool showDot;

  @override
  Widget build(BuildContext context) {
    final p = KeelPalette.of(context);
    final fg = tone.onSoft(p);
    return Container(
      height: KeelSize.badge,
      padding: const EdgeInsets.symmetric(horizontal: KeelSpace.s2),
      decoration: BoxDecoration(
        color: tone.soft(p),
        borderRadius: KeelRadius.brXs,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (showDot) ...[
            KeelStatusDot(tone: tone, size: KeelSize.badgeDot, color: fg),
            const SizedBox(width: 6),
          ],
          Text(
            label.toUpperCase(),
            style: KeelText.overline.copyWith(color: fg, letterSpacing: 0.8),
            maxLines: 1,
          ),
        ],
      ),
    );
  }
}
