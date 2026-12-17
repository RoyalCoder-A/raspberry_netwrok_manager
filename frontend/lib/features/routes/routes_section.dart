import 'package:material_ui/material_ui.dart';

import '../../design_system/design_system.dart';
import '../../models/network.dart';
import '../../models/route.dart';
import '../hotspot/hotspot_controller.dart';
import '../vpn/vpn_controller.dart';
import 'route_edit_page.dart';
import 'routes_controller.dart';

/// Badge tone and label for a route status.
(KeelTone, String) routeStatusBadge(RouteStatus status) => switch (status) {
  RouteStatus.active => (KeelTone.success, 'Active'),
  RouteStatus.waiting => (KeelTone.signal, 'Waiting'),
  RouteStatus.error => (KeelTone.danger, 'Error'),
  RouteStatus.disabled => (KeelTone.neutral, 'Off'),
};

/// The dashboard's "Routes" section: the ordered policy routes with a
/// summary, live status and an on/off switch, plus "Add route". A long
/// press drags a route to another position (first match wins). Tapping a
/// row opens its edit page.
///
/// Managed over HTTP only; without an HTTP client it shows a hint instead.
/// The VPN names, hotspots and [interfaces] feed the summaries and the
/// edit page's pickers.
class RoutesSection extends StatelessWidget {
  const RoutesSection({
    super.key,
    required this.controller,
    required this.vpn,
    required this.hotspot,
    required this.interfaces,
  });

  final RoutesController controller;
  final VpnController vpn;
  final HotspotController hotspot;

  /// The Pi's Wi-Fi and Ethernet interfaces, from the dashboard.
  final List<NetInterface> interfaces;

  static const _padding = EdgeInsets.fromLTRB(
    KeelSpace.s4,
    KeelSpace.s2,
    KeelSpace.s4,
    0,
  );

  String? _vpnName(int id) {
    for (final c in vpn.configs) {
      if (c.id == id) return c.name;
    }
    return null;
  }

  RoutePickerData _pickerData() => RoutePickerData(
    interfaces: interfaces,
    vpns: vpn.configs,
    hotspots: hotspot.list?.hotspots ?? const [],
  );

  Future<void> _open(BuildContext context, PolicyRoute? route) async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => RouteEditPage(
          controller: controller,
          data: _pickerData(),
          route: route,
        ),
      ),
    );
  }

  Future<void> _toggle(BuildContext context, PolicyRoute route, bool on) async {
    final messenger = ScaffoldMessenger.of(context);
    final error = await controller.setEnabled(route.id, enabled: on);
    if (error == null) return;
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(error)));
  }

  Future<void> _reorder(
    BuildContext context,
    int oldIndex,
    int newIndex,
  ) async {
    final messenger = ScaffoldMessenger.of(context);
    final error = await controller.reorder(oldIndex, newIndex);
    if (error == null) return;
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text("Couldn't reorder: $error")));
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      // VPN names appear in the summaries.
      listenable: Listenable.merge([controller, vpn]),
      builder: (context, _) {
        final c = controller;
        final list = c.list;
        final routes = c.routes;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            KeelOverline(list == null ? 'Routes' : 'Routes · ${routes.length}'),
            if (!c.available)
              const Padding(
                padding: _padding,
                child: KeelNotice(
                  tone: KeelTone.signal,
                  title: "Routes need the Pi's network",
                  body:
                      'Put this phone on the same network as the Pi to add '
                      'or manage routes. They are not managed over Bluetooth.',
                ),
              )
            else ...[
              if (list != null && !c.toolsAvailable)
                const Padding(
                  padding: _padding,
                  child: KeelNotice(
                    tone: KeelTone.warning,
                    title: "The routing tools aren't installed on the Pi",
                    body:
                        'Routes stay saved but have no effect until you '
                        'install them on the Pi: sudo apt install iproute2 '
                        'nftables procps',
                  ),
                ),
              if (c.error != null)
                Padding(
                  padding: _padding,
                  child: KeelNotice(
                    tone: KeelTone.danger,
                    title: "Couldn't load the routes",
                    body: c.error,
                  ),
                ),
              if (list == null && c.loading)
                const Padding(
                  padding: EdgeInsets.all(KeelSpace.s4),
                  child: KeelStatus(
                    tone: KeelTone.signal,
                    label: 'Loading routes…',
                  ),
                )
              else if (list != null && routes.isEmpty)
                const _Hint(
                  'No routes yet. Add one to send traffic from a hotspot, a '
                  'local network or this Pi through a VPN or interface, or '
                  'to block it.',
                ),
              if (routes.isNotEmpty) ...[
                const SizedBox(height: KeelSpace.s2),
                // One list group; the reorderable list replaces the rows.
                KeelList(
                  children: [
                    ReorderableListView.builder(
                      shrinkWrap: true,
                      physics: const NeverScrollableScrollPhysics(),
                      buildDefaultDragHandles: false,
                      itemCount: routes.length,
                      onReorderItem: (from, to) => _reorder(context, from, to),
                      itemBuilder: (context, i) {
                        final r = routes[i];
                        return ReorderableDelayedDragStartListener(
                          key: ValueKey('route-${r.id}'),
                          index: i,
                          enabled: c.canReorder,
                          child: _RouteRow(
                            route: r,
                            first: i == 0,
                            summary: r.summary(_vpnName),
                            busy: c.isBusy(r.id),
                            locked: c.reordering,
                            onTap: () => _open(context, r),
                            onToggle: (on) => _toggle(context, r, on),
                          ),
                        );
                      },
                    ),
                  ],
                ),
                const SizedBox(height: KeelSpace.s2),
                const _Hint(
                  'The first matching route wins. Long-press a route and drag '
                  'it to change the order. IPv4 only.',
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
                      onPressed: c.canAdd ? () => _open(context, null) : null,
                      icon: const Icon(Icons.add_sharp),
                      label: const Text('Add route'),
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
              if (list != null && routes.length >= maxRoutes)
                const Padding(
                  padding: EdgeInsets.only(top: KeelSpace.s2),
                  child: _Hint(
                    'The Pi holds up to $maxRoutes routes. Delete one to add '
                    'another.',
                  ),
                ),
            ],
          ],
        );
      },
    );
  }
}

class _RouteRow extends StatelessWidget {
  const _RouteRow({
    required this.route,
    required this.first,
    required this.summary,
    required this.busy,
    required this.locked,
    required this.onTap,
    required this.onToggle,
  });

  final PolicyRoute route;

  /// No divider above the first row.
  final bool first;
  final String summary;
  final bool busy;

  /// A reorder runs: no taps or switches until it's done.
  final bool locked;
  final VoidCallback onTap;
  final ValueChanged<bool> onToggle;

  static IconData _icon(RouteVia via) => switch (via) {
    VpnVia() => Icons.vpn_lock_sharp,
    InterfaceVia() => Icons.alt_route_sharp,
    BlockVia() => Icons.block_sharp,
  };

  @override
  Widget build(BuildContext context) {
    final p = KeelPalette.of(context);
    final r = route;
    final (tone, label) = routeStatusBadge(r.status);
    final row = KeelListRow(
      title: r.name,
      leadIcon: _icon(r.via),
      leadStatus: tone,
      onTap: busy || locked ? null : onTap,
      subtitle: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            summary,
            style: KeelText.dataSm.copyWith(color: p.inkMuted),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          const SizedBox(height: KeelSpace.s1),
          Row(
            children: [
              KeelBadge(tone: tone, label: label),
              if (r.detail != null) ...[
                const SizedBox(width: KeelSpace.s2),
                Flexible(
                  child: Text(
                    r.detail!,
                    style: KeelText.bodySm.copyWith(color: p.inkMuted),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ],
          ),
        ],
      ),
      trailing: busy
          ? const SizedBox.square(
              dimension: KeelSize.iconMd,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : Semantics(
              label: r.enabled ? 'Turn off ${r.name}' : 'Turn on ${r.name}',
              child: Switch(
                value: r.enabled,
                onChanged: locked ? null : onToggle,
              ),
            ),
    );
    if (first) return row;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Divider(
          height: KeelBorder.hairline,
          thickness: KeelBorder.hairline,
          indent: KeelSize.rowDividerInset,
          color: p.line,
        ),
        row,
      ],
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
