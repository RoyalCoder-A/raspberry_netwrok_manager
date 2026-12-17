import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../design_system/design_system.dart';
import '../../models/hotspot.dart';
import 'hotspot_controller.dart';

/// The devices on the hotspot of [iface]: connected, leased or blocked,
/// each with **Block** / **Unblock**.
///
/// Refreshes every [refreshInterval] while open and on pull-to-refresh.
/// The timer stops when the page is closed.
class HotspotClientsPage extends StatefulWidget {
  const HotspotClientsPage({
    super.key,
    required this.controller,
    required this.iface,
    this.refreshInterval = const Duration(seconds: 5),
  });

  final HotspotController controller;
  final String iface;
  final Duration refreshInterval;

  @override
  State<HotspotClientsPage> createState() => _HotspotClientsPageState();
}

class _HotspotClientsPageState extends State<HotspotClientsPage> {
  List<HotspotClient>? _clients;
  String? _error;
  bool _loading = false;
  final Set<String> _busy = {};
  Timer? _timer;

  /// Bumped by every block/unblock, so a list fetched before it doesn't
  /// overwrite the newer one it returned.
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
    _timer = Timer.periodic(widget.refreshInterval, (_) {
      // Skips a tick while a fetch or a block/unblock runs.
      if (!_loading && _busy.isEmpty) unawaited(_refresh());
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    _timer = null;
    super.dispose();
  }

  Future<void> _refresh() async {
    if (!mounted || _loading) return;
    final generation = _generation;
    setState(() => _loading = true);
    final result = await widget.controller.clients(widget.iface);
    if (!mounted) return;
    setState(() {
      _loading = false;
      if (generation != _generation) return;
      final clients = result.clients;
      if (clients != null) _clients = clients;
      _error = result.error;
    });
  }

  Future<void> _setBlocked(HotspotClient client, bool blocked) async {
    if (_busy.contains(client.mac)) return;
    _generation++;
    setState(() => _busy.add(client.mac));
    final result = await widget.controller.setBlocked(
      widget.iface,
      client.mac,
      blocked: blocked,
    );
    if (!mounted) return;
    setState(() {
      _busy.remove(client.mac);
      final clients = result.clients;
      if (clients != null) _clients = clients;
    });
    final error = result.error;
    if (error != null) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(error)));
    }
  }

  @override
  Widget build(BuildContext context) {
    final clients = _clients;
    final connected = clients?.where((c) => c.connected).length;
    return Scaffold(
      appBar: AppBar(title: const Text('Hotspot clients')),
      body: RefreshIndicator(
        onRefresh: _refresh,
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.only(bottom: KeelSpace.s8),
          children: [
            KeelOverline(
              connected == null
                  ? widget.iface
                  : '${widget.iface} · $connected connected',
            ),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  KeelSpace.s4,
                  0,
                  KeelSpace.s4,
                  KeelSpace.s3,
                ),
                child: KeelNotice(
                  tone: KeelTone.danger,
                  title: "Couldn't load the clients",
                  body: _error,
                ),
              ),
            if (clients == null && _loading)
              const Padding(
                padding: EdgeInsets.all(KeelSpace.s4),
                child: KeelStatus(
                  tone: KeelTone.signal,
                  label: 'Loading clients…',
                ),
              )
            else if (clients != null && clients.isEmpty)
              const _Hint('No devices yet.')
            else if (clients != null)
              KeelList(
                children: [
                  for (final c in clients)
                    _ClientRow(
                      key: ValueKey('client-${c.mac}'),
                      client: c,
                      busy: _busy.contains(c.mac),
                      onBlocked: (blocked) => _setBlocked(c, blocked),
                    ),
                ],
              ),
            const Padding(
              padding: EdgeInsets.only(top: KeelSpace.s4),
              child: _Hint(
                'Blocked devices may stay joined, but the Pi drops all their '
                'traffic.',
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ClientRow extends StatelessWidget {
  const _ClientRow({
    super.key,
    required this.client,
    required this.busy,
    required this.onBlocked,
  });

  final HotspotClient client;
  final bool busy;
  final ValueChanged<bool> onBlocked;

  @override
  Widget build(BuildContext context) {
    final p = KeelPalette.of(context);
    final c = client;
    final hostname = c.hostname;
    final tone = c.blocked
        ? KeelTone.danger
        : c.connected
        ? KeelTone.success
        : KeelTone.neutral;
    final name = hostname ?? c.mac;
    return KeelListRow(
      title: name,
      leadIcon: Icons.devices_sharp,
      leadStatus: tone,
      subtitle: Row(
        children: [
          KeelStatusDot(
            tone: c.connected ? KeelTone.success : KeelTone.neutral,
          ),
          const SizedBox(width: KeelSpace.s2),
          if (c.blocked) ...[
            const KeelBadge(tone: KeelTone.danger, label: 'Blocked'),
            const SizedBox(width: KeelSpace.s2),
          ],
          Flexible(
            child: Text(
              [if (hostname != null) c.mac, c.ip ?? 'No IP'].join(' · '),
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
          : TextButton(
              style: c.blocked
                  ? KeelButtonSize.small
                  : TextButton.styleFrom(foregroundColor: p.danger)
                        .merge(KeelButtonSize.small),
              onPressed: () => onBlocked(!c.blocked),
              child: Text(
                c.blocked ? 'Unblock' : 'Block',
                semanticsLabel: c.blocked ? 'Unblock $name' : 'Block $name',
              ),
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
