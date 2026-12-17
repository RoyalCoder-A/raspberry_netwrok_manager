import 'package:material_ui/material_ui.dart';

import '../../ble/pi_discovery.dart';
import '../../ble/pi_link.dart';
import '../../ble/presence_scanner.dart';
import '../../data/pi_repository.dart';
import '../../data/pi_secrets.dart';
import '../../design_system/design_system.dart';
import '../../models/pi.dart';
import '../../net/phone_wifi.dart';
import '../add_pi/add_pi_page.dart';
import '../dashboard/dashboard_controller.dart';
import '../dashboard/dashboard_page.dart';
import 'large_app_bar.dart';
import 'pi_list_controller.dart';
import 'pi_row.dart';

/// Start screen: the saved Pis and whether each one is in BLE range.
class PiListPage extends StatefulWidget {
  const PiListPage({
    super.key,
    required this.repository,
    required this.scanner,
    required this.discovery,
    required this.secrets,
    required this.phoneWifi,
    required this.linkFactory,
    required this.apiClientFactory,
  });

  final PiRepository repository;
  final PresenceScanner scanner;
  final PiDiscovery discovery;
  final PiSecrets secrets;
  final PhoneWifi phoneWifi;

  /// Creates the BLE link the dashboard uses (one per visit).
  final PiLink Function() linkFactory;
  final PiApiClientFactory apiClientFactory;

  @override
  State<PiListPage> createState() => _PiListPageState();
}

class _PiListPageState extends State<PiListPage> {
  late final PiListController _controller = PiListController(
    repository: widget.repository,
    scanner: widget.scanner,
  );

  @override
  void initState() {
    super.initState();
    _controller.load();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  /// True from tapping Add Pi or Manage until the start screen has reloaded
  /// after that page closed. Blocks a second route and presence rescans,
  /// whose late stopScan would race Add Pi's scan or the dashboard connect.
  bool _navigating = false;

  Future<void> _rescan() =>
      _navigating ? Future<void>.value() : _controller.rescan();

  /// Runs [visit] with presence scanning stopped, then reloads. Ignored while
  /// another visit is in progress.
  Future<void> _visit(Future<void> Function() visit) async {
    if (_navigating) return;
    _navigating = true;
    try {
      // Let the presence scan fully stop first: a late stopScan would end
      // the next BLE scan, and scanning slows down connecting.
      await _controller.stop();
      if (!mounted) return;
      await visit();
      // Let any BLE scan fully stop before the presence scan starts again
      // (a late stopScan would kill it), then reload and rescan.
      await widget.discovery.idle();
      if (!mounted) return;
      await _controller.load();
    } finally {
      _navigating = false;
    }
  }

  Future<void> _openManage(Pi pi) => _visit(() async {
    final link = widget.linkFactory();
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => DashboardPage(
          pi: pi,
          link: link,
          secrets: widget.secrets,
          apiClientFactory: widget.apiClientFactory,
          phoneWifi: widget.phoneWifi,
        ),
      ),
    );
    await link.disconnect();
  });

  // Always reload afterwards: a Pi may have been saved even if the page
  // didn't return it.
  Future<void> _openAddPi() => _visit(() async {
    await Navigator.of(context).push(
      MaterialPageRoute<Pi>(
        builder: (_) => AddPiPage(
          repository: widget.repository,
          discovery: widget.discovery,
        ),
      ),
    );
  });

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _controller,
      builder: (context, _) {
        final c = _controller;
        final hasPis = c.pis.isNotEmpty;
        final failure = c.failure;
        return Scaffold(
          floatingActionButton: hasPis
              ? FloatingActionButton(
                  tooltip: 'Add Pi',
                  onPressed: _openAddPi,
                  child: const Icon(Icons.add_sharp),
                )
              : null,
          body: RefreshIndicator(
            onRefresh: _rescan,
            child: CustomScrollView(
              physics: const AlwaysScrollableScrollPhysics(),
              slivers: [
                KeelLargeSliverAppBar(
                  title: 'Pis',
                  actions: [
                    IconButton(
                      tooltip: 'Rescan',
                      onPressed: _rescan,
                      icon: const Icon(Icons.refresh_sharp),
                    ),
                  ],
                ),
                if (failure != null)
                  SliverPadding(
                    padding: const EdgeInsets.fromLTRB(
                      KeelSpace.s4,
                      KeelSpace.s4,
                      KeelSpace.s4,
                      0,
                    ),
                    sliver: SliverToBoxAdapter(
                      child: ScannerFailureNotice(reason: failure),
                    ),
                  ),
                if (c.loading)
                  const SliverToBoxAdapter(child: SizedBox.shrink())
                else if (!hasPis)
                  SliverFillRemaining(
                    hasScrollBody: false,
                    child: _EmptyState(onAddPi: _openAddPi),
                  )
                else ...[
                  SliverToBoxAdapter(
                    child: KeelOverline('Saved · ${c.pis.length}'),
                  ),
                  SliverToBoxAdapter(
                    child: KeelList(
                      children: [
                        for (final pi in c.pis)
                          PiRow(
                            key: ValueKey(pi.id),
                            pi: pi,
                            status: c.statusOf(pi),
                            onManage: () => _openManage(pi),
                          ),
                      ],
                    ),
                  ),
                  // Keeps the last row clear of the FAB.
                  const SliverToBoxAdapter(
                    child: SizedBox(height: KeelSize.fab + KeelSpace.s8),
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
  }
}

/// Warning banner explaining why presence couldn't be checked.
class ScannerFailureNotice extends StatelessWidget {
  const ScannerFailureNotice({super.key, required this.reason});

  final PresenceFailureReason reason;

  /// Title and body copy: state the fact, then the fix.
  static (String, String) copyFor(PresenceFailureReason reason) =>
      switch (reason) {
        PresenceFailureReason.bluetoothOff => (
          'Bluetooth is off',
          'Turn it on to see which Pis are nearby.',
        ),
        PresenceFailureReason.permissionDenied => (
          'Bluetooth permission needed',
          'Allow Bluetooth access for this app in Settings to see which Pis '
              'are nearby.',
        ),
        PresenceFailureReason.locationOff => (
          'Location is off',
          'Turn on Location to see which Pis are nearby.',
        ),
        PresenceFailureReason.unsupported => (
          'Bluetooth LE not available',
          "This device can't detect nearby Pis.",
        ),
        PresenceFailureReason.unknown => (
          'Scan failed',
          'Pull down to try again.',
        ),
      };

  @override
  Widget build(BuildContext context) {
    final (title, body) = copyFor(reason);
    return KeelNotice(tone: KeelTone.warning, title: title, body: body);
  }
}

class _EmptyState extends StatelessWidget {
  const _EmptyState({required this.onAddPi});

  final VoidCallback onAddPi;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final p = KeelPalette.of(context);
    return Padding(
      padding: const EdgeInsets.all(KeelSpace.s6),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Text(
            'No Pis yet',
            style: textTheme.titleLarge,
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: KeelSpace.s2),
          Text(
            'Add a Pi to manage its network from here.',
            style: textTheme.bodyMedium?.copyWith(color: p.inkMuted),
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: KeelSpace.s6),
          FilledButton(
            style: KeelButtonSize.large,
            onPressed: onAddPi,
            child: const Text('Add Pi'),
          ),
        ],
      ),
    );
  }
}
