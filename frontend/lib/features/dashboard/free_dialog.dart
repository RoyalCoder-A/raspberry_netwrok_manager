import 'package:material_ui/material_ui.dart';

import '../../design_system/design_system.dart';

/// Asks to confirm freeing [iface]. Pops with `true` to free, else `false`.
///
/// [carriesAppIp]: the app talks to the Pi over [iface]'s IP; the dialog
/// then says the app will reconnect over the other interface.
class FreeDialog extends StatelessWidget {
  const FreeDialog({super.key, required this.iface, this.carriesAppIp = false});

  final String iface;
  final bool carriesAppIp;

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text('Free $iface?'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'It will disconnect and stay disconnected until you use it again.',
          ),
          if (carriesAppIp) ...[
            const SizedBox(height: KeelSpace.s3),
            const Text(
              'The app reaches the Pi over this interface. It will reconnect '
              'over the other interface.',
            ),
          ],
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(true),
          child: Text('Free', semanticsLabel: 'Free $iface'),
        ),
      ],
    );
  }
}
