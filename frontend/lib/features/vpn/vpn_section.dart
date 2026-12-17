import 'package:material_ui/material_ui.dart';

import '../../design_system/design_system.dart';
import '../../models/vpn.dart';
import 'vpn_controller.dart';
import 'vpn_edit_page.dart';

/// Badge tone and label for a tunnel state.
(KeelTone, String) vpnStateBadge(VpnState state) => switch (state) {
  VpnState.connected => (KeelTone.success, 'Connected'),
  VpnState.connecting => (KeelTone.signal, 'Connecting'),
  VpnState.failed => (KeelTone.danger, 'Failed'),
  VpnState.disconnected => (KeelTone.neutral, 'Off'),
};

/// The dashboard's "VPN" section: every stored OpenVPN config with its
/// state, tunnel IP and an on/off switch, plus "Add VPN". Any number of
/// configs can be on at once. Tapping a row opens its edit page.
///
/// Managed over HTTP only; without an HTTP client it shows a hint instead.
class VpnSection extends StatelessWidget {
  const VpnSection({super.key, required this.controller});

  final VpnController controller;

  static const _padding = EdgeInsets.fromLTRB(
    KeelSpace.s4,
    KeelSpace.s2,
    KeelSpace.s4,
    0,
  );

  Future<void> _open(BuildContext context, VpnConfig? config) async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => VpnEditPage(controller: controller, config: config),
      ),
    );
  }

  Future<void> _toggle(BuildContext context, VpnConfig config, bool on) async {
    final messenger = ScaffoldMessenger.of(context);
    final error = on
        ? await controller.connect(config.id)
        : await controller.disconnect(config.id);
    if (error == null) return;
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(error)));
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final c = controller;
        final list = c.list;
        final configs = c.configs;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            KeelOverline(list == null ? 'VPN' : 'VPN · ${configs.length}'),
            if (!c.available)
              const Padding(
                padding: _padding,
                child: KeelNotice(
                  tone: KeelTone.signal,
                  title: "VPNs need the Pi's network",
                  body:
                      'Put this phone on the same network as the Pi to add '
                      'or manage VPNs. Bluetooth is too slow for config files.',
                ),
              )
            else ...[
              if (list != null && !list.openvpnInstalled)
                const Padding(
                  padding: _padding,
                  child: KeelNotice(
                    tone: KeelTone.warning,
                    title: "OpenVPN isn't installed on the Pi",
                    body: 'Install openvpn on the Pi: sudo apt install openvpn',
                  ),
                ),
              if (c.error != null)
                Padding(
                  padding: _padding,
                  child: KeelNotice(
                    tone: KeelTone.danger,
                    title: "Couldn't load the VPNs",
                    body: c.error,
                  ),
                ),
              if (list == null && c.loading)
                const Padding(
                  padding: EdgeInsets.all(KeelSpace.s4),
                  child: KeelStatus(
                    tone: KeelTone.signal,
                    label: 'Loading VPNs…',
                  ),
                )
              else if (list != null && configs.isEmpty)
                const _Hint('No VPNs yet. Add an OpenVPN config file.'),
              if (configs.isNotEmpty) ...[
                const SizedBox(height: KeelSpace.s2),
                KeelList(
                  children: [
                    for (final v in configs)
                      _VpnRow(
                        key: ValueKey('vpn-${v.id}'),
                        config: v,
                        busy: c.isBusy(v.id),
                        onTap: () => _open(context, v),
                        onToggle: (on) => _toggle(context, v, on),
                      ),
                  ],
                ),
              ],
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  KeelSpace.s4,
                  KeelSpace.s3,
                  KeelSpace.s4,
                  0,
                ),
                child: Wrap(
                  spacing: KeelSpace.s2,
                  runSpacing: KeelSpace.s2,
                  children: [
                    OutlinedButton.icon(
                      style: KeelButtonSize.small,
                      onPressed: list != null && c.canAdd
                          ? () => _open(context, null)
                          : null,
                      icon: const Icon(Icons.add_sharp),
                      label: const Text('Add VPN'),
                    ),
                    if (c.error != null)
                      TextButton(
                        style: KeelButtonSize.small,
                        onPressed: c.loading ? null : c.load,
                        child: const Text('Retry'),
                      ),
                  ],
                ),
              ),
              if (list != null && !c.canAdd)
                const Padding(
                  padding: EdgeInsets.only(top: KeelSpace.s2),
                  child: _Hint(
                    'The Pi holds up to $maxVpnConfigs VPNs. Delete one to '
                    'add another.',
                  ),
                ),
            ],
          ],
        );
      },
    );
  }
}

class _VpnRow extends StatelessWidget {
  const _VpnRow({
    super.key,
    required this.config,
    required this.busy,
    required this.onTap,
    required this.onToggle,
  });

  final VpnConfig config;
  final bool busy;
  final VoidCallback onTap;
  final ValueChanged<bool> onToggle;

  @override
  Widget build(BuildContext context) {
    final p = KeelPalette.of(context);
    final v = config;
    final (tone, label) = vpnStateBadge(v.state);
    // A failed tunnel shows off, so switching it on reconnects it.
    final on = v.autoconnect && v.state != VpnState.failed;
    return KeelListRow(
      title: v.name,
      leadIcon: Icons.vpn_lock_sharp,
      leadStatus: tone,
      onTap: busy ? null : onTap,
      subtitle: Row(
        children: [
          KeelBadge(tone: tone, label: label),
          const SizedBox(width: KeelSpace.s2),
          Flexible(
            child: Text(
              [
                v.ipv4 ?? v.device,
                if (v.proxy != null) 'via proxy',
              ].join(' · '),
              style: KeelText.dataSm.copyWith(color: p.inkMuted),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
      trailing: busy
          ? const SizedBox.square(
              dimension: KeelSize.iconMd,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : Semantics(
              label: on ? 'Disconnect ${v.name}' : 'Connect ${v.name}',
              child: Switch(value: on, onChanged: onToggle),
            ),
    );
  }
}

class _Hint extends StatelessWidget {
  const _Hint(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    final p = KeelPalette.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: KeelSpace.s4),
      child: Text(text, style: KeelText.bodySm.copyWith(color: p.inkMuted)),
    );
  }
}
