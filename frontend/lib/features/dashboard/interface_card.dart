import 'package:material_ui/material_ui.dart';

import '../../design_system/design_system.dart';
import '../../models/network.dart';
import '../wifi/network_picker_controller.dart';

/// Badge tone and label for an interface state.
(KeelTone, String) interfaceStateBadge(InterfaceState state) => switch (state) {
  InterfaceState.connected => (KeelTone.success, 'Connected'),
  InterfaceState.connecting => (KeelTone.signal, 'Connecting'),
  InterfaceState.disconnected => (KeelTone.danger, 'Not connected'),
  InterfaceState.unavailable => (KeelTone.neutral, 'Unavailable'),
};

/// One Wi-Fi interface: network, signal, IP, the latest switch and a button
/// to change (or, when disconnected, connect) the network.
///
/// A free interface shows a Free badge, "Reserved for later use", a **Use
/// again** button and **Change network**. Otherwise a **Free** action shows
/// when [onFree] is given.
///
/// A free interface also shows [hotspot] (the hotspot panel), as does one
/// whose hotspot is enabled even if it isn't free (e.g. the Pi lost its
/// free list), so it can still be turned off. While its
/// hotspot is on ([hotspotOn]), Use again, Change network and Free are
/// disabled with the hint "Turn off the hotspot first".
class InterfaceCard extends StatelessWidget {
  const InterfaceCard({
    super.key,
    required this.iface,
    required this.onPick,
    this.onFree,
    this.onUseAgain,
    this.enabled = true,
    this.working = false,
    this.hotspot,
    this.hotspotOn = false,
  });

  final NetInterface iface;

  /// Opens the network picker for [iface]. Null disables the button.
  final VoidCallback? onPick;

  /// Asks to free [iface]. Null hides the Free action.
  final VoidCallback? onFree;

  /// Unfrees [iface] (free cards only). Null disables the button.
  final VoidCallback? onUseAgain;

  /// False disables every action, e.g. while a free or unfree runs.
  final bool enabled;

  /// A free or unfree runs on this interface.
  final bool working;

  /// The hotspot panel, shown on free cards, and on any card whose hotspot
  /// is on ([hotspotOn]) so it can always be turned off.
  final Widget? hotspot;

  /// The hotspot on this interface is enabled: the interface must stay
  /// free, so the actions that would use or free it are disabled.
  final bool hotspotOn;

  @override
  Widget build(BuildContext context) {
    final p = KeelPalette.of(context);
    final i = iface;
    final free = i.free;
    final (tone, label) = free
        ? (KeelTone.neutral, 'Free')
        : interfaceStateBadge(i.state);
    final op = i.operation;
    final busy = op?.isConnecting ?? false;
    final canPick = onPick != null && !busy && enabled && !hotspotOn;
    final hotspot = this.hotspot;
    final connected = i.isConnected;
    final onFree = this.onFree;
    final onUseAgain = this.onUseAgain;

    final Widget pick;
    if (connected || free) {
      pick = OutlinedButton(
        style: KeelButtonSize.small,
        onPressed: canPick ? onPick : null,
        child: Text(
          'Change network',
          semanticsLabel: 'Change network on ${i.name}',
        ),
      );
    } else {
      pick = FilledButton(
        style: KeelButtonSize.small,
        onPressed: canPick && i.state != InterfaceState.unavailable
            ? onPick
            : null,
        child: Text('Connect', semanticsLabel: 'Connect ${i.name}'),
      );
    }

    return Container(
      margin: const EdgeInsets.symmetric(horizontal: KeelSpace.s4),
      padding: const EdgeInsets.all(KeelSpace.s4),
      decoration: BoxDecoration(
        color: p.surface,
        border: Border.all(color: p.line, width: KeelBorder.hairline),
        borderRadius: KeelRadius.brXs,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.wifi_sharp, size: KeelSize.iconSm, color: p.ink),
              const SizedBox(width: KeelSpace.s2),
              Expanded(
                child: Text(
                  i.name,
                  style: KeelText.title.copyWith(color: p.ink),
                ),
              ),
              KeelBadge(tone: tone, label: label),
            ],
          ),
          const SizedBox(height: KeelSpace.s3),
          if (free)
            Text(
              'Reserved for later use',
              style: KeelText.body.copyWith(color: p.inkMuted),
            )
          else if (connected || i.ssid != null) ...[
            Text(
              i.ssid ?? 'Unknown network',
              style: KeelText.bodyLg.copyWith(color: p.ink),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            const SizedBox(height: KeelSpace.s1),
            Text(
              [
                if (i.signal != null) 'Signal ${i.signal}%',
                i.ipv4 ?? 'No IP',
              ].join(' · '),
              style: KeelText.dataSm.copyWith(color: p.inkMuted),
            ),
          ] else
            Text(
              i.state == InterfaceState.unavailable
                  ? 'Not available on the Pi.'
                  : 'Not connected',
              style: KeelText.body.copyWith(color: p.inkMuted),
            ),
          if (op != null) ...[
            const SizedBox(height: KeelSpace.s3),
            _OperationView(op: op),
          ],
          if (working) ...[
            const SizedBox(height: KeelSpace.s3),
            KeelStatus(
              tone: KeelTone.signal,
              label: free ? 'Bringing ${i.name} back…' : 'Freeing ${i.name}…',
            ),
          ],
          if ((free || hotspotOn) && hotspot != null) ...[
            const SizedBox(height: KeelSpace.s3),
            Divider(height: KeelSpace.s4, color: p.line),
            hotspot,
          ],
          if (hotspotOn) ...[
            const SizedBox(height: KeelSpace.s3),
            Text(
              'Turn off the hotspot first',
              style: KeelText.bodySm.copyWith(color: p.inkMuted),
            ),
          ],
          const SizedBox(height: KeelSpace.s4),
          Wrap(
            spacing: KeelSpace.s2,
            runSpacing: KeelSpace.s2,
            children: [
              if (free)
                FilledButton(
                  style: KeelButtonSize.small,
                  onPressed: enabled && !hotspotOn && onUseAgain != null
                      ? onUseAgain
                      : null,
                  child: Text(
                    'Use again',
                    semanticsLabel: 'Use ${i.name} again',
                  ),
                ),
              pick,
              if (!free && onFree != null)
                TextButton(
                  style: KeelButtonSize.small,
                  onPressed: enabled && !busy && !hotspotOn ? onFree : null,
                  child: Text('Free', semanticsLabel: 'Free ${i.name}'),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class _OperationView extends StatelessWidget {
  const _OperationView({required this.op});

  final WifiOperation op;

  @override
  Widget build(BuildContext context) => switch (op.state) {
    WifiOperationState.connecting => KeelStatus(
      tone: KeelTone.signal,
      label: 'Switching to ${op.ssid}…',
    ),
    WifiOperationState.succeeded => const SizedBox.shrink(),
    WifiOperationState.failed => KeelNotice(
      tone: KeelTone.danger,
      title: "Couldn't connect to ${op.ssid}",
      body: [
        connectErrorText(op.error),
        if (op.reverted) 'Reverted to previous network.',
      ].join(' '),
    ),
  };
}

/// One Ethernet interface, read-only.
class EthernetRow extends StatelessWidget {
  const EthernetRow({super.key, required this.iface});

  final NetInterface iface;

  @override
  Widget build(BuildContext context) {
    final (tone, label) = interfaceStateBadge(iface.state);
    final ip = iface.ipv4;
    return KeelListRow(
      title: iface.name,
      leadIcon: Icons.settings_ethernet_sharp,
      leadStatus: tone,
      subtitle: KeelStatus(tone: tone, label: label),
      trailing: ip == null ? null : Text(ip, style: KeelText.dataSm),
    );
  }
}
