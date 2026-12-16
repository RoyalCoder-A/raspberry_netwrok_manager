import 'package:material_ui/material_ui.dart';

import '../../design_system/design_system.dart';
import '../../models/pi.dart';
import 'pi_list_controller.dart';

/// One saved Pi on the start screen: name, presence status, and a Manage
/// button when it's in range.
class PiRow extends StatelessWidget {
  const PiRow({
    super.key,
    required this.pi,
    required this.status,
    required this.onManage,
  });

  final Pi pi;
  final PiStatus status;
  final VoidCallback onManage;

  static KeelTone toneOf(PiStatus status) => switch (status) {
    PiStatus.available => KeelTone.success,
    PiStatus.unavailable => KeelTone.danger,
    PiStatus.scanning => KeelTone.signal,
  };

  static String labelOf(PiStatus status) => switch (status) {
    PiStatus.available => 'Available',
    PiStatus.unavailable => 'Not in range',
    PiStatus.scanning => 'Scanning',
  };

  @override
  Widget build(BuildContext context) {
    final tone = toneOf(status);
    return KeelListRow(
      title: pi.name,
      leadIcon: Icons.dns_sharp,
      leadStatus: tone,
      subtitle: KeelStatus(tone: tone, label: labelOf(status)),
      trailing: status == PiStatus.available
          ? FilledButton.tonal(
              style: KeelButtonSize.small,
              onPressed: onManage,
              child: Text('Manage', semanticsLabel: 'Manage ${pi.name}'),
            )
          : null,
    );
  }
}
