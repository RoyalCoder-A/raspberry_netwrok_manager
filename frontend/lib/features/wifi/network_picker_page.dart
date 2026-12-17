import 'package:material_ui/material_ui.dart';

import '../../design_system/design_system.dart';
import '../../models/network.dart';
import '../../net/phone_wifi.dart';
import 'network_picker_controller.dart';
import 'password_dialog.dart';
import 'wifi_transport.dart';

/// Picks a Wi-Fi network for one interface of the Pi and switches to it.
///
/// Pops with `true` once a connect was sent to the Pi (whatever the
/// outcome), so the dashboard reloads; `null` otherwise.
class NetworkPickerPage extends StatefulWidget {
  const NetworkPickerPage({
    super.key,
    required this.iface,
    required this.transport,
    this.fallback,
    required this.phoneWifi,
    this.pollInterval = const Duration(seconds: 2),
    this.pollTimeout = const Duration(seconds: 45),
  });

  final String iface;
  final WifiTransport transport;

  /// Used when polling over [transport] can't reach the Pi (BLE).
  final WifiTransport? fallback;
  final PhoneWifi phoneWifi;
  final Duration pollInterval;
  final Duration pollTimeout;

  @override
  State<NetworkPickerPage> createState() => _NetworkPickerPageState();
}

class _NetworkPickerPageState extends State<NetworkPickerPage> {
  late final NetworkPickerController _controller = NetworkPickerController(
    iface: widget.iface,
    transport: widget.transport,
    fallback: widget.fallback,
    phoneWifi: widget.phoneWifi,
    pollInterval: widget.pollInterval,
    pollTimeout: widget.pollTimeout,
  );

  @override
  void initState() {
    super.initState();
    _controller.start();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _pick(String ssid) async {
    String? password;
    if (_controller.isSecure(ssid)) {
      password = await showDialog<String>(
        context: context,
        builder: (_) => PasswordDialog(ssid: ssid),
      );
      if (password == null || !mounted) return;
    }
    await _controller.connect(ssid, password);
  }

  void _done() => Navigator.of(context).pop(_controller.attempted);

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _controller,
      builder: (context, _) {
        final c = _controller;
        return PopScope<bool>(
          canPop: !c.attempted,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop) _done();
          },
          child: Scaffold(
            appBar: AppBar(
              title: Text('Wi-Fi · ${widget.iface}'),
              actions: [
                if (c.phase == PickerPhase.browsing)
                  IconButton(
                    tooltip: 'Rescan',
                    onPressed: c.scanning ? null : c.rescan,
                    icon: const Icon(Icons.refresh_sharp),
                  ),
                const SizedBox(width: KeelSpace.s1),
              ],
            ),
            body: switch (c.phase) {
              PickerPhase.browsing => _NetworkList(
                controller: c,
                onPick: _pick,
              ),
              PickerPhase.connecting => _Progress(
                iface: widget.iface,
                ssid: c.target ?? '',
              ),
              PickerPhase.succeeded => _Outcome(
                notice: KeelNotice(
                  tone: KeelTone.success,
                  title: 'Connected to ${c.target}',
                  body: '${widget.iface} is on the new network.',
                ),
                onDone: _done,
              ),
              PickerPhase.failed => _Outcome(
                notice: KeelNotice(
                  tone: KeelTone.danger,
                  title: "Couldn't connect to ${c.target}",
                  body: [
                    connectErrorText(c.error),
                    if (c.reverted) 'Reverted to previous network.',
                  ].join(' '),
                ),
                onDone: _done,
                onRetry: c.backToList,
              ),
              PickerPhase.timedOut => _Outcome(
                notice: const KeelNotice(
                  tone: KeelTone.warning,
                  title: 'No answer from the Pi',
                  body:
                      'It may have switched networks. The dashboard checks '
                      'again.',
                ),
                onDone: _done,
              ),
            },
          ),
        );
      },
    );
  }
}

class _NetworkList extends StatelessWidget {
  const _NetworkList({required this.controller, required this.onPick});

  final NetworkPickerController controller;
  final void Function(String ssid) onPick;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final p = KeelPalette.of(context);
    final phoneSsid = c.phoneSsid;
    final scanError = c.scanError;
    final requestError = c.requestError;
    return RefreshIndicator(
      onRefresh: c.rescan,
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        children: [
          if (requestError != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                KeelSpace.s4,
                KeelSpace.s4,
                KeelSpace.s4,
                0,
              ),
              child: KeelNotice(
                tone: KeelTone.danger,
                title: "Couldn't send the request",
                body: requestError,
              ),
            ),
          if (phoneSsid != null) ...[
            const KeelOverline('This phone'),
            KeelList(
              children: [
                KeelListRow(
                  key: const ValueKey('phone-network'),
                  title: "Use phone's network",
                  subtitle: Text(phoneSsid),
                  leadIcon: Icons.smartphone_sharp,
                  trailing: const Icon(Icons.chevron_right_sharp),
                  onTap: () => onPick(phoneSsid),
                ),
              ],
            ),
          ],
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              const Expanded(child: KeelOverline('Networks')),
              if (c.scanning)
                const Padding(
                  padding: EdgeInsets.fromLTRB(
                    0,
                    0,
                    KeelSpace.s4,
                    KeelSpace.s2,
                  ),
                  child: KeelStatus(tone: KeelTone.signal, label: 'Scanning'),
                ),
            ],
          ),
          if (scanError != null)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: KeelSpace.s4),
              child: KeelNotice(
                tone: KeelTone.warning,
                title: 'Scan failed',
                body: '$scanError Pull down to try again.',
              ),
            )
          else if (c.networks.isNotEmpty)
            KeelList(
              children: [
                for (final n in c.networks)
                  WifiNetworkRow(
                    key: ValueKey('network-${n.ssid}'),
                    network: n,
                    onTap: n.inUse ? null : () => onPick(n.ssid),
                  ),
              ],
            )
          else if (!c.scanning)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: KeelSpace.s4),
              child: Text(
                'No networks found. Pull down to scan again.',
                style: KeelText.bodySm.copyWith(color: p.inkMuted),
              ),
            ),
          const SizedBox(height: KeelSpace.s8),
        ],
      ),
    );
  }
}

/// One scanned network: SSID, signal, lock icon when secure and a
/// **Connected** badge when the interface is on it.
class WifiNetworkRow extends StatelessWidget {
  const WifiNetworkRow({super.key, required this.network, this.onTap});

  final WifiNetwork network;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final n = network;
    return KeelListRow(
      title: n.ssid,
      leadIcon: Icons.wifi_sharp,
      subtitle: Text('${n.secure ? 'Secured' : 'Open'} · Signal ${n.signal}%'),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (n.secure) const Icon(Icons.lock_sharp, semanticLabel: 'Secured'),
          if (n.inUse) ...[
            if (n.secure) const SizedBox(width: KeelSpace.s2),
            const KeelBadge(tone: KeelTone.success, label: 'Connected'),
          ],
        ],
      ),
      onTap: onTap,
    );
  }
}

class _Progress extends StatelessWidget {
  const _Progress({required this.iface, required this.ssid});

  final String iface;
  final String ssid;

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
            const CircularProgressIndicator(),
            const SizedBox(height: KeelSpace.s6),
            Text(
              'Connecting to $ssid',
              style: textTheme.titleLarge,
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: KeelSpace.s2),
            Text(
              '$iface is switching networks. This can take up to a minute.',
              style: textTheme.bodyMedium?.copyWith(color: p.inkMuted),
              textAlign: TextAlign.center,
            ),
          ],
        ),
      ),
    );
  }
}

class _Outcome extends StatelessWidget {
  const _Outcome({required this.notice, required this.onDone, this.onRetry});

  final KeelNotice notice;
  final VoidCallback onDone;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.all(KeelSpace.s4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          notice,
          const SizedBox(height: KeelSpace.s6),
          FilledButton(
            style: KeelButtonSize.large,
            onPressed: onDone,
            child: const Text('Done'),
          ),
          if (onRetry != null) ...[
            const SizedBox(height: KeelSpace.s2),
            OutlinedButton(
              style: KeelButtonSize.large,
              onPressed: onRetry,
              child: const Text('Try another network'),
            ),
          ],
        ],
      ),
    );
  }
}
