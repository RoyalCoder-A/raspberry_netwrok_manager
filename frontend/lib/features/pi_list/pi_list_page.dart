import 'package:material_ui/material_ui.dart';

import '../../ble/pi_discovery.dart';
import '../../ble/presence_scanner.dart';
import '../../data/pi_repository.dart';
import '../../design_system/design_system.dart';
import '../../models/pi.dart';
import '../add_pi/add_pi_page.dart';
import '../manage_pi/manage_pi_page.dart';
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
  });

  final PiRepository repository;
  final PresenceScanner scanner;
  final PiDiscovery discovery;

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

  void _openManage(Pi pi) {
    Navigator.of(context)
        .push(MaterialPageRoute<void>(builder: (_) => ManagePiPage(pi: pi)));
  }

  Future<void> _openAddPi() async {
    await Navigator.of(context).push(
      MaterialPageRoute<Pi>(
        builder: (_) => AddPiPage(
          repository: widget.repository,
          discovery: widget.discovery,
        ),
      ),
    );
    // Add Pi's discovery scan replaced any running presence scan. Wait until
    // it has fully stopped (a late stopScan would kill a new scan), then
    // reload and rescan. Always reload: a Pi may have been saved even if the
    // page didn't return it.
    await widget.discovery.idle();
    if (!mounted) return;
    await _controller.load();
  }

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
            onRefresh: c.rescan,
            child: CustomScrollView(
              physics: const AlwaysScrollableScrollPhysics(),
              slivers: [
                KeelLargeSliverAppBar(
                  title: 'Pis',
                  actions: [
                    IconButton(
                      tooltip: 'Rescan',
                      onPressed: c.rescan,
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
