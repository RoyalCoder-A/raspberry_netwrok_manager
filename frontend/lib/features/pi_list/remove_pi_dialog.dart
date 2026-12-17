import 'package:material_ui/material_ui.dart';

import '../../design_system/design_system.dart';

/// Asks whether to remove a saved Pi from this phone. Pops with `true` only
/// when the user taps Remove.
class RemovePiDialog extends StatelessWidget {
  const RemovePiDialog({super.key, required this.name});

  /// Name of the Pi to remove.
  final String name;

  /// Shows the dialog. True only for an explicit Remove; Cancel, a barrier
  /// tap or back press give false.
  static Future<bool> show(BuildContext context, {required String name}) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (_) => RemovePiDialog(name: name),
    );
    return confirmed == true;
  }

  @override
  Widget build(BuildContext context) {
    final p = KeelPalette.of(context);
    return AlertDialog(
      title: Text('Remove $name?'),
      content: const Text(
        'It will be removed from this phone along with its saved PIN and '
        'token. You can add it again later.',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: p.danger,
            foregroundColor: p.onDanger,
          ),
          onPressed: () => Navigator.of(context).pop(true),
          child: const Text('Remove'),
        ),
      ],
    );
  }
}
