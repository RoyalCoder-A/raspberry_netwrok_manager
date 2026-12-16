import 'package:material_ui/material_ui.dart';

import '../keel_theme.dart';
import '../tokens.dart';
import 'status.dart';

/// Full-width soft banner (`kl-notice`): icon and bold title in the tone's
/// strong colour, body in `ink`. Not a left-border card.
///
/// Copy: state the fact, then the fix.
class KeelNotice extends StatelessWidget {
  const KeelNotice({
    super.key,
    required this.tone,
    required this.title,
    this.body,
    this.icon,
  });

  final KeelTone tone;
  final String title;
  final String? body;

  /// Defaults to a sharp icon matching the tone.
  final IconData? icon;

  static IconData _defaultIcon(KeelTone tone) => switch (tone) {
    KeelTone.success => Icons.check_circle_sharp,
    KeelTone.warning => Icons.warning_sharp,
    KeelTone.danger => Icons.error_sharp,
    KeelTone.signal || KeelTone.neutral => Icons.info_sharp,
  };

  @override
  Widget build(BuildContext context) {
    final p = KeelPalette.of(context);
    final fg = tone.strong(p);
    return Semantics(
      container: true,
      liveRegion: true,
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(
          horizontal: KeelSpace.s4,
          vertical: KeelSpace.s3,
        ),
        decoration: BoxDecoration(
          color: tone.soft(p),
          borderRadius: KeelRadius.brXs,
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(icon ?? _defaultIcon(tone), color: fg, size: KeelSize.iconMd),
            const SizedBox(width: KeelSpace.s3),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    title,
                    style: KeelText.body.copyWith(
                      color: fg,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  if (body != null)
                    Text(body!, style: KeelText.bodySm.copyWith(color: p.ink)),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
