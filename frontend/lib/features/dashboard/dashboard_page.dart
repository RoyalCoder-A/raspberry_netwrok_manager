import 'package:material_ui/material_ui.dart';

import '../../ble/pi_link.dart';
import '../../data/pi_secrets.dart';
import '../../design_system/design_system.dart';
import '../../models/network.dart';
import '../../models/pi.dart';
import '../../net/phone_wifi.dart';
import '../hotspot/hotspot_controller.dart';
import '../hotspot/hotspot_panel.dart';
import '../reset/reset_page.dart';
import '../routes/routes_controller.dart';
import '../routes/routes_section.dart';
import '../vpn/vpn_controller.dart';
import '../vpn/vpn_section.dart';
import '../wifi/network_picker_page.dart';
import 'dashboard_controller.dart';
import 'free_dialog.dart';
import 'interface_card.dart';
import 'pin_dialog.dart';

/// Dashboard of one Pi: its IP, status and network interfaces. Each Wi-Fi
/// interface can be switched to another network.
///
/// Uses [link] while visible and disconnects it when closed.
class DashboardPage extends StatefulWidget {
  const DashboardPage({
    super.key,
    required this.pi,
    required this.link,
    required this.secrets,
    required this.apiClientFactory,
    required this.phoneWifi,
    this.pollInterval = const Duration(seconds: 2),
    this.pollTimeout = const Duration(seconds: 45),
  });

  final Pi pi;
  final PiLink link;
  final PiSecrets secrets;
  final PiApiClientFactory apiClientFactory;
  final PhoneWifi phoneWifi;

  /// Network picker polling (see `NetworkPickerController`).
  final Duration pollInterval;
  final Duration pollTimeout;

  /// Status badge tone and label of a dashboard phase.
  static (KeelTone, String) statusOf(DashboardPhase phase) => switch (phase) {
    DashboardPhase.connecting ||
    DashboardPhase.needsPin ||
    DashboardPhase.authorizing ||
    DashboardPhase.loading => (KeelTone.signal, 'Connecting'),
    DashboardPhase.online => (KeelTone.success, 'Online'),
    DashboardPhase.noNetwork => (KeelTone.warning, 'No network'),
    DashboardPhase.unreachable => (KeelTone.warning, 'Unreachable'),
    DashboardPhase.failed => (KeelTone.danger, 'Failed'),
  };

  @override
  State<DashboardPage> createState() => _DashboardPageState();
}

class _DashboardPageState extends State<DashboardPage> {
  late final DashboardController _controller = DashboardController(
    pi: widget.pi,
    link: widget.link,
    secrets: widget.secrets,
    apiClientFactory: widget.apiClientFactory,
  );

  /// VPN configs, over the dashboard's HTTP client (none over BLE).
  late final VpnController _vpn = VpnController(
    client: () => _controller.apiClient,
    refreshToken: _controller.refreshApiToken,
  );

  /// Hotspots on free Wi-Fi interfaces, over HTTP only (like the VPNs).
  late final HotspotController _hotspot = HotspotController(
    client: () => _controller.apiClient,
    refreshToken: _controller.refreshApiToken,
  );

  /// Policy routes, over HTTP only (like the VPNs).
  late final RoutesController _routes = RoutesController(
    client: () => _controller.apiClient,
    refreshToken: _controller.refreshApiToken,
  );

  bool _pinOpen = false;
  bool _pickerOpen = false;
  bool _resetOpen = false;

  @override
  void initState() {
    super.initState();
    _controller.addListener(_onChanged);
    _controller.start();
  }

  @override
  void dispose() {
    _controller.removeListener(_onChanged);
    _vpn.dispose();
    _hotspot.dispose();
    _routes.dispose();
    _controller.dispose();
    super.dispose();
  }

  void _onChanged() {
    if (!mounted) return;
    final c = _controller;
    // Loads VPNs once the HTTP client is there (or a new one), drops them
    // when the dashboard falls back to BLE.
    _vpn.sync();
    _hotspot.sync();
    _routes.sync();
    if (c.phase == DashboardPhase.needsPin) {
      // Not over the picker: the dialog's Cancel would pop the picker
      // instead of the dashboard. Asked once the picker closes.
      if (!_pickerOpen) _askPin();
      return;
    }
    if (_pickerOpen || _pinOpen) return;
    final iface = c.takeAutoPickerInterface();
    if (iface != null) _openPicker(iface);
  }

  Future<void> _askPin() async {
    if (_pinOpen) return;
    _pinOpen = true;
    final stay = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => PinDialog(controller: _controller),
    );
    _pinOpen = false;
    if (!mounted) return;
    if (stay != true) {
      Navigator.of(context).maybePop();
      return;
    }
    _onChanged();
  }

  Future<void> _openPicker(String iface) async {
    if (_pickerOpen) return;
    _pickerOpen = true;
    final c = _controller;
    final attempted = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => NetworkPickerPage(
          iface: iface,
          transport: c.transport,
          fallback: c.fallbackTransport,
          phoneWifi: widget.phoneWifi,
          pollInterval: widget.pollInterval,
          pollTimeout: widget.pollTimeout,
        ),
      ),
    );
    _pickerOpen = false;
    if (!mounted) return;
    if (c.phase == DashboardPhase.needsPin) {
      // Deferred while the picker was open.
      _onChanged();
      return;
    }
    // The Pi may have moved networks: re-read Info over BLE and reload.
    if (attempted == true) await c.refresh();
  }

  Future<void> _free(NetInterface iface) async {
    final c = _controller;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (_) =>
          FreeDialog(iface: iface.name, carriesAppIp: c.carriesAppIp(iface)),
    );
    if (confirmed != true || !mounted) return;
    await _afterFreeChange(c.free(iface.name));
  }

  Future<void> _unfree(String iface) =>
      _afterFreeChange(_controller.unfree(iface));

  /// Reloads the dashboard and, over HTTP, the VPNs, hotspots and routes.
  Future<void> _refresh() async {
    await _controller.refresh();
    if (mounted) {
      await Future.wait([_vpn.load(), _hotspot.load(), _routes.load()]);
    }
  }

  /// Frees or unfrees [iface], then reloads the hotspots (their `state`
  /// depends on the interface).
  Future<void> _afterFreeChange(Future<String?> change) async {
    final error = await change;
    if (!mounted) return;
    _showError(error);
    await _hotspot.load();
  }

  /// Opens the reset page (HTTP only; over BLE a hint instead), then
  /// reloads the dashboard: a reset may have changed every section.
  Future<void> _openReset() async {
    if (_resetOpen) return;
    final c = _controller;
    if (c.apiClient == null) {
      _showError(
        "Reset needs the Pi's network. Put this phone on the same network "
        'as the Pi.',
      );
      return;
    }
    _resetOpen = true;
    await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => ResetPage(
          client: () => c.apiClient,
          refreshToken: c.refreshApiToken,
        ),
      ),
    );
    _resetOpen = false;
    if (!mounted) return;
    await _refresh();
  }

  void _showError(String? error) {
    if (error == null || !mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(error)));
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      // The hotspots decide which card actions are disabled.
      listenable: Listenable.merge([_controller, _hotspot]),
      builder: (context, _) {
        final c = _controller;
        final status = c.status;
        final name = widget.pi.name.trim();
        return PopScope(
          onPopInvokedWithResult: (didPop, _) {
            // Disconnect now, not after the exit animation, so the link
            // drop isn't shown as a failure.
            if (didPop) c.close();
          },
          child: Scaffold(
            appBar: AppBar(
              title: Text(name.isEmpty ? 'Pi' : name),
              actions: [
                IconButton(
                  tooltip: 'Reload',
                  onPressed: c.refreshing ? null : _refresh,
                  icon: const Icon(Icons.refresh_sharp),
                ),
                PopupMenuButton<_DashboardMenu>(
                  key: const ValueKey('dashboard-menu'),
                  tooltip: 'More',
                  icon: const Icon(Icons.more_vert_sharp),
                  onSelected: (item) => switch (item) {
                    _DashboardMenu.reset => _openReset(),
                  },
                  itemBuilder: (_) => const [
                    PopupMenuItem(
                      key: ValueKey('dashboard-menu-reset'),
                      value: _DashboardMenu.reset,
                      child: Text('Reset Pi…'),
                    ),
                  ],
                ),
                const SizedBox(width: KeelSpace.s1),
              ],
            ),
            body: RefreshIndicator(
              onRefresh: _refresh,
              child: ListView(
                physics: const AlwaysScrollableScrollPhysics(),
                children: [
                  _Header(controller: c, name: name),
                  ..._notices(c),
                  if (status != null && c.phase != DashboardPhase.failed) ...[
                    // Nothing to list while NetworkManager is down.
                    if (!c.networkManagerDown) ..._interfaces(status),
                    // VPNs don't need NetworkManager.
                    VpnSection(controller: _vpn),
                    // Routes don't need NetworkManager either.
                    RoutesSection(
                      controller: _routes,
                      vpn: _vpn,
                      hotspot: _hotspot,
                      interfaces: status.interfaces,
                    ),
                  ] else if (c.phase != DashboardPhase.failed)
                    _Waiting(phase: c.phase),
                  const SizedBox(height: KeelSpace.s8),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  List<Widget> _notices(DashboardController c) {
    final ip = c.info?.ip;
    final notice = switch (c.phase) {
      DashboardPhase.noNetwork => const KeelNotice(
        tone: KeelTone.warning,
        title: 'The Pi has no network',
        body: 'Connect a Wi-Fi interface below. Managing over Bluetooth.',
      ),
      DashboardPhase.unreachable => KeelNotice(
        tone: KeelTone.warning,
        title: "Can't reach the Pi at $ip",
        body:
            'Put this phone on the same network to use it directly. '
            'Managing over Bluetooth.',
      ),
      DashboardPhase.failed => KeelNotice(
        tone: KeelTone.danger,
        title: "Can't manage the Pi",
        body: c.error,
      ),
      _ => null,
    };
    const padding = EdgeInsets.fromLTRB(
      KeelSpace.s4,
      KeelSpace.s2,
      KeelSpace.s4,
      0,
    );
    return [
      if (notice != null) Padding(padding: padding, child: notice),
      if (c.networkManagerDown && c.phase != DashboardPhase.failed)
        const Padding(
          padding: padding,
          child: KeelNotice(
            tone: KeelTone.warning,
            title: "NetworkManager isn't running on the Pi",
            body:
                "Wi-Fi can't be listed or changed until it runs. Start it on "
                'the Pi, then reload.',
          ),
        ),
      if (c.phase == DashboardPhase.failed)
        Padding(
          padding: const EdgeInsets.all(KeelSpace.s4),
          child: FilledButton(
            style: KeelButtonSize.large,
            onPressed: c.retry,
            child: const Text('Retry'),
          ),
        ),
    ];
  }

  List<Widget> _interfaces(NetworkStatus status) {
    final wifi = status.wifiInterfaces;
    final ethernet = status.ethernetInterfaces;
    return [
      KeelOverline('Wi-Fi · ${wifi.length}'),
      if (wifi.isEmpty)
        const _Hint('No Wi-Fi interfaces.')
      else
        for (final (n, i) in wifi.indexed) ...[
          if (n > 0) const SizedBox(height: KeelSpace.s3),
          _card(i),
        ],
      if (ethernet.isNotEmpty) ...[
        const KeelOverline('Ethernet'),
        KeelList(
          children: [
            for (final i in ethernet)
              EthernetRow(key: ValueKey('iface-${i.name}'), iface: i),
          ],
        ),
      ],
    ];
  }

  Widget _card(NetInterface i) {
    final c = _controller;
    final enabled = c.freeingIface == null;
    // The backend keeps a hotspot interface free and answers 409 to Use
    // again / connect / Free; the card disables them up front.
    final hotspotOn = _hotspot.isEnabled(i.name);
    return InterfaceCard(
      key: ValueKey('iface-${i.name}'),
      iface: i,
      onPick: () => _openPicker(i.name),
      onFree: c.canFree(i) ? () => _free(i) : null,
      onUseAgain: i.free ? () => _unfree(i.name) : null,
      enabled: enabled,
      working: c.freeingIface == i.name,
      hotspotOn: hotspotOn,
      // Only free Wi-Fi interfaces offer a hotspot. An enabled one shows
      // anyway (e.g. the Pi lost its free list), so it can be turned off:
      // its buttons above are disabled until then.
      hotspot: (i.free || hotspotOn) && i.kind == InterfaceKind.wifi
          ? HotspotPanel(controller: _hotspot, iface: i.name, enabled: enabled)
          : null,
    );
  }
}

/// Entries of the dashboard's overflow menu.
enum _DashboardMenu { reset }

class _Header extends StatelessWidget {
  const _Header({required this.controller, required this.name});

  final DashboardController controller;
  final String name;

  @override
  Widget build(BuildContext context) {
    final p = KeelPalette.of(context);
    final c = controller;
    final info = c.info;
    final (tone, label) = DashboardPage.statusOf(c.phase);
    final String address;
    if (info == null) {
      address = '—';
    } else if (info.ip == null) {
      address = 'No network';
    } else {
      address = '${info.ip}:${info.port}';
    }
    final version = c.status?.version ?? info?.version;
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        KeelSpace.s4,
        KeelSpace.s4,
        KeelSpace.s4,
        KeelSpace.s2,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  name.isEmpty ? 'Pi' : name,
                  style: KeelText.headline.copyWith(color: p.ink),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              KeelBadge(tone: tone, label: label, showDot: true),
            ],
          ),
          const SizedBox(height: KeelSpace.s2),
          Text(
            address,
            key: const ValueKey('dashboard-address'),
            style: KeelText.data.copyWith(color: p.ink),
          ),
          if (version != null) ...[
            const SizedBox(height: KeelSpace.s1),
            Text(
              'Version $version',
              style: KeelText.bodySm.copyWith(color: p.inkMuted),
            ),
          ],
          if (c.refreshing) ...[
            const SizedBox(height: KeelSpace.s2),
            const KeelStatus(tone: KeelTone.signal, label: 'Updating'),
          ],
        ],
      ),
    );
  }
}

class _Waiting extends StatelessWidget {
  const _Waiting({required this.phase});

  final DashboardPhase phase;

  @override
  Widget build(BuildContext context) {
    final label = switch (phase) {
      DashboardPhase.connecting => 'Connecting over Bluetooth…',
      DashboardPhase.needsPin => 'Waiting for the PIN…',
      DashboardPhase.authorizing => 'Unlocking…',
      _ => 'Loading…',
    };
    return Padding(
      padding: const EdgeInsets.all(KeelSpace.s8),
      child: Column(
        children: [
          // No spinner while waiting for the user.
          if (phase != DashboardPhase.needsPin) ...[
            const CircularProgressIndicator(),
            const SizedBox(height: KeelSpace.s4),
          ],
          _Hint(label),
        ],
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
      child: Text(
        text,
        style: KeelText.bodySm.copyWith(color: p.inkMuted),
        textAlign: TextAlign.center,
      ),
    );
  }
}
