import 'package:material_ui/material_ui.dart';

import '../../design_system/design_system.dart';
import '../../models/hotspot.dart';
import 'hotspot_clients_page.dart';
import 'hotspot_controller.dart';
import 'hotspot_edit_page.dart';

/// Badge tone and label for a hotspot state.
(KeelTone, String) hotspotStateBadge(HotspotState state) => switch (state) {
  HotspotState.on => (KeelTone.success, 'On'),
  HotspotState.starting => (KeelTone.signal, 'Starting'),
  HotspotState.failed => (KeelTone.danger, 'Failed'),
  HotspotState.off => (KeelTone.neutral, 'Off'),
};

/// The hotspot part of a **free** Wi-Fi interface card: an on/off switch,
/// the state, SSID, gateway/subnet and client count, plus **Settings** and
/// **Clients**. Without a config it offers **Set up hotspot**.
///
/// Managed over HTTP only; without an HTTP client it shows a short hint
/// and no actions.
class HotspotPanel extends StatelessWidget {
  const HotspotPanel({
    super.key,
    required this.controller,
    required this.iface,
    this.enabled = true,
  });

  final HotspotController controller;

  /// Name of the free Wi-Fi interface.
  final String iface;

  /// False disables every action, e.g. while the interface is being freed
  /// or used again.
  final bool enabled;

  Future<void> _openSettings(BuildContext context, Hotspot? hotspot) async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => HotspotEditPage(
          controller: controller,
          iface: iface,
          hotspot: hotspot,
        ),
      ),
    );
  }

  Future<void> _openClients(BuildContext context) async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) =>
            HotspotClientsPage(controller: controller, iface: iface),
      ),
    );
  }

  Future<void> _toggle(BuildContext context, bool on) async {
    final messenger = ScaffoldMessenger.of(context);
    final error = await controller.setEnabled(iface, enabled: on);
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
        if (!c.available) {
          return const _Muted(
            "Put this phone on the Pi's network to run a hotspot here.",
          );
        }
        if (c.unsupported) return const SizedBox.shrink();
        final list = c.list;
        if (list == null) {
          if (c.error != null) {
            return KeelNotice(
              tone: KeelTone.danger,
              title: "Couldn't load the hotspot",
              body: c.error,
            );
          }
          return const KeelStatus(
            tone: KeelTone.signal,
            label: 'Loading hotspot…',
          );
        }
        final hotspot = list.of(iface);
        final busy = c.isBusy(iface);
        final canAct = enabled && !busy;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (!list.firewallAvailable) ...[
              const KeelNotice(
                tone: KeelTone.warning,
                title: 'Install nftables on the Pi to use the hotspot',
                body: 'sudo apt install nftables',
              ),
              const SizedBox(height: KeelSpace.s3),
            ],
            if (hotspot == null)
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: OutlinedButton.icon(
                  style: KeelButtonSize.small,
                  onPressed: canAct ? () => _openSettings(context, null) : null,
                  icon: const Icon(Icons.wifi_tethering_sharp),
                  label: Text(
                    'Set up hotspot',
                    semanticsLabel: 'Set up a hotspot on $iface',
                  ),
                ),
              )
            else
              _HotspotView(
                hotspot: hotspot,
                busy: busy,
                // Turning on needs nftables; turning off never does.
                onToggle: canAct && (list.firewallAvailable || hotspot.enabled)
                    ? (on) => _toggle(context, on)
                    : null,
                onSettings: canAct
                    ? () => _openSettings(context, hotspot)
                    : null,
                onClients: enabled ? () => _openClients(context) : null,
              ),
          ],
        );
      },
    );
  }
}

class _HotspotView extends StatelessWidget {
  const _HotspotView({
    required this.hotspot,
    required this.busy,
    required this.onToggle,
    required this.onSettings,
    required this.onClients,
  });

  final Hotspot hotspot;
  final bool busy;
  final ValueChanged<bool>? onToggle;
  final VoidCallback? onSettings;
  final VoidCallback? onClients;

  @override
  Widget build(BuildContext context) {
    final p = KeelPalette.of(context);
    final h = hotspot;
    final (tone, label) = hotspotStateBadge(h.state);
    final clients = h.clientsConnected;
    final error = h.error;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(
              Icons.wifi_tethering_sharp,
              size: KeelSize.iconSm,
              color: p.ink,
            ),
            const SizedBox(width: KeelSpace.s2),
            Text('Hotspot', style: KeelText.titleSm.copyWith(color: p.ink)),
            const SizedBox(width: KeelSpace.s2),
            KeelBadge(tone: tone, label: label),
            const Spacer(),
            if (busy)
              const SizedBox.square(
                dimension: KeelSize.iconMd,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            else
              Semantics(
                label: h.enabled
                    ? 'Turn off the hotspot ${h.ssid}'
                    : 'Turn on the hotspot ${h.ssid}',
                child: Switch(value: h.enabled, onChanged: onToggle),
              ),
          ],
        ),
        const SizedBox(height: KeelSpace.s2),
        Text(
          h.ssid,
          style: KeelText.bodyLg.copyWith(color: p.ink),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        const SizedBox(height: KeelSpace.s1),
        Text(
          [
            '${h.gateway} · ${h.subnet}',
            '$clients ${clients == 1 ? 'client' : 'clients'}',
          ].join(' · '),
          style: KeelText.dataSm.copyWith(color: p.inkMuted),
        ),
        if (h.state == HotspotState.failed) ...[
          const SizedBox(height: KeelSpace.s3),
          KeelNotice(
            tone: KeelTone.danger,
            title: "The hotspot didn't start",
            body: error ?? 'The Pi retries every 30 seconds.',
          ),
        ],
        const SizedBox(height: KeelSpace.s3),
        Wrap(
          spacing: KeelSpace.s2,
          runSpacing: KeelSpace.s2,
          children: [
            OutlinedButton(
              style: KeelButtonSize.small,
              onPressed: onSettings,
              child: const Text('Settings', semanticsLabel: 'Hotspot settings'),
            ),
            OutlinedButton(
              style: KeelButtonSize.small,
              onPressed: onClients,
              child: const Text('Clients', semanticsLabel: 'Hotspot clients'),
            ),
          ],
        ),
      ],
    );
  }
}

class _Muted extends StatelessWidget {
  const _Muted(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Text(
    text,
    style: KeelText.bodySm.copyWith(color: KeelPalette.of(context).inkMuted),
  );
}
