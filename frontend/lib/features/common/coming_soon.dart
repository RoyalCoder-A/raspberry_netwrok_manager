import 'package:material_ui/material_ui.dart';

import '../../design_system/design_system.dart';

/// Centred "Coming soon" body for pages that aren't built yet.
class ComingSoon extends StatelessWidget {
  const ComingSoon({super.key, required this.body});

  final String body;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final p = KeelPalette.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(KeelSpace.s6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              'Coming soon',
              style: textTheme.titleLarge,
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: KeelSpace.s2),
            Text(
              body,
              style: textTheme.bodyMedium?.copyWith(color: p.inkMuted),
              textAlign: TextAlign.center,
            ),
          ],
        ),
      ),
    );
  }
}
