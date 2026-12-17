import 'package:material_ui/material_ui.dart';

import '../../ble/pi_discovery.dart';
import '../../data/pi_repository.dart';
import '../../design_system/design_system.dart';
import '../../models/pi.dart';
import '../pi_list/pi_list_page.dart';
import 'add_pi_controller.dart';

/// Scans for nearby Pis and saves the one the user picks. Pops with the new
/// [Pi], or `null` if nothing was added. Leaving the page stops the scan.
class AddPiPage extends StatefulWidget {
  const AddPiPage({
    super.key,
    required this.repository,
    required this.discovery,
  });

  final PiRepository repository;
  final PiDiscovery discovery;

  @override
  State<AddPiPage> createState() => _AddPiPageState();
}

class _AddPiPageState extends State<AddPiPage> {
  late final AddPiController _controller = AddPiController(
    repository: widget.repository,
    discovery: widget.discovery,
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

  /// True from a successful save until the page pops with the new Pi. The
  /// page then ignores taps, rescans and back, so the result can't be lost.
  bool _closing = false;

  Future<void> _pick(DiscoveredPi pi) async {
    if (_closing) return;
    final added = await showDialog<Pi>(
      context: context,
      // Only the dialog's own buttons close it, so a save in progress can't
      // be dismissed and lost (see NameDialog's PopScope).
      barrierDismissible: false,
      builder: (_) => NameDialog(controller: _controller, pi: pi),
    );
    if (added == null || !mounted) return;
    setState(() => _closing = true);
    // Stop the discovery scan before the list starts its presence scan;
    // a late stopScan would otherwise kill that scan.
    await _controller.stop();
    if (!mounted) return;
    if (ModalRoute.of(context)?.isCurrent ?? false) {
      Navigator.of(context).pop(added);
    }
  }

  Future<void> _rescan() => _closing ? Future.value() : _controller.rescan();

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _controller,
      builder: (context, _) {
        final c = _controller;
        final failure = c.failure;
        final ended = !c.loading && !c.scanning;
        return PopScope(
          canPop: !_closing,
          child: Scaffold(
            appBar: AppBar(
              title: const Text('Add Pi'),
              actions: [
                IconButton(
                  tooltip: 'Rescan',
                  onPressed: c.loading || _closing ? null : _rescan,
                  icon: const Icon(Icons.refresh_sharp),
                ),
                const SizedBox(width: KeelSpace.s1),
              ],
            ),
            body: RefreshIndicator(
              onRefresh: _rescan,
              child: CustomScrollView(
                physics: const AlwaysScrollableScrollPhysics(),
                slivers: [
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
                  SliverToBoxAdapter(
                    child: _NearbyHeader(scanning: c.scanning || c.loading),
                  ),
                  if (c.results.isNotEmpty)
                    SliverToBoxAdapter(
                      child: KeelList(
                        children: [
                          for (final pi in c.results)
                            DiscoveredPiRow(
                              key: ValueKey(pi.bleId),
                              pi: pi,
                              added: c.isSaved(pi.bleId),
                              onTap: () => _pick(pi),
                            ),
                        ],
                      ),
                    )
                  else if (ended)
                    SliverFillRemaining(
                      hasScrollBody: false,
                      child: _EmptyState(onRescan: _rescan),
                    )
                  else
                    const SliverToBoxAdapter(child: _LookingHint()),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _NearbyHeader extends StatelessWidget {
  const _NearbyHeader({required this.scanning});

  final bool scanning;

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        const Expanded(child: KeelOverline('Nearby')),
        if (scanning)
          const Padding(
            padding: EdgeInsets.fromLTRB(0, 0, KeelSpace.s4, KeelSpace.s2),
            child: KeelStatus(tone: KeelTone.signal, label: 'Scanning'),
          ),
      ],
    );
  }
}

/// One Pi found by the scan: name and signal. Saved Pis are disabled and
/// marked **Added**.
class DiscoveredPiRow extends StatelessWidget {
  const DiscoveredPiRow({
    super.key,
    required this.pi,
    required this.added,
    required this.onTap,
  });

  final DiscoveredPi pi;
  final bool added;
  final VoidCallback onTap;

  /// Unnamed Pis show this instead of an empty title.
  static const unnamed = 'Unnamed Pi';

  /// Rough signal strength for an RSSI in dBm.
  static String signalLabel(int rssi) {
    if (rssi >= -60) return 'Strong';
    if (rssi >= -75) return 'Good';
    return 'Weak';
  }

  @override
  Widget build(BuildContext context) {
    final name = pi.name.trim().isEmpty ? unnamed : pi.name;
    return Semantics(
      enabled: !added,
      child: KeelListRow(
        title: name,
        leadIcon: Icons.dns_sharp,
        subtitle: Text('Signal ${signalLabel(pi.rssi)} · ${pi.rssi} dBm'),
        trailing: added
            ? const KeelBadge(tone: KeelTone.neutral, label: 'Added')
            : const Icon(Icons.chevron_right_sharp),
        onTap: added ? null : onTap,
      ),
    );
  }
}

class _LookingHint extends StatelessWidget {
  const _LookingHint();

  @override
  Widget build(BuildContext context) {
    final p = KeelPalette.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: KeelSpace.s4),
      child: Text(
        'Looking for Pis nearby…',
        style: KeelText.bodySm.copyWith(color: p.inkMuted),
      ),
    );
  }
}

class _EmptyState extends StatelessWidget {
  const _EmptyState({required this.onRescan});

  final VoidCallback onRescan;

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
            'No Pis found',
            style: textTheme.titleLarge,
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: KeelSpace.s2),
          Text(
            'Make sure the Pi is powered on and close to this phone, then '
            'rescan.',
            style: textTheme.bodyMedium?.copyWith(color: p.inkMuted),
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: KeelSpace.s6),
          FilledButton(
            style: KeelButtonSize.large,
            onPressed: onRescan,
            child: const Text('Rescan'),
          ),
        ],
      ),
    );
  }
}

/// Asks for the name of the Pi to add. Pops with the saved [Pi], or `null`.
class NameDialog extends StatefulWidget {
  const NameDialog({super.key, required this.controller, required this.pi});

  final AddPiController controller;
  final DiscoveredPi pi;

  @override
  State<NameDialog> createState() => _NameDialogState();
}

class _NameDialogState extends State<NameDialog> {
  late final TextEditingController _text;
  String? _error;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    final suggestion = widget.controller.suggestName(widget.pi);
    _text = TextEditingController(text: suggestion)
      ..selection = TextSelection(
        baseOffset: 0,
        extentOffset: suggestion.length,
      );
  }

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_saving) return;
    final c = widget.controller;
    final error = c.validateName(_text.text);
    if (error != null) {
      setState(() => _error = error);
      return;
    }
    setState(() => _saving = true);
    Pi? added;
    String? failure;
    try {
      added = await c.add(widget.pi, _text.text);
      if (added == null && !c.isSaved(widget.pi.bleId)) {
        // Storage changed meanwhile and the name is no longer valid.
        failure = c.validateName(_text.text) ?? "Couldn't save. Try again.";
      }
    } catch (e) {
      debugPrint('NameDialog: saving failed: $e');
      failure = "Couldn't save. Try again.";
    }
    if (!mounted) return;
    if (failure == null) {
      // Saved, or the Pi was saved meanwhile (its row now shows Added).
      Navigator.of(context).pop(added);
      return;
    }
    setState(() {
      _saving = false;
      _error = failure;
    });
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: !_saving,
      child: AlertDialog(
        title: const Text('Name this Pi'),
        content: TextField(
          controller: _text,
          autofocus: true,
          enabled: !_saving,
          textInputAction: TextInputAction.done,
          decoration: InputDecoration(labelText: 'Name', errorText: _error),
          onChanged: (_) {
            if (_error != null) setState(() => _error = null);
          },
          onSubmitted: (_) => _save(),
        ),
        actions: [
          TextButton(
            onPressed: _saving ? null : () => Navigator.of(context).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: _saving ? null : _save,
            child: const Text('Save'),
          ),
        ],
      ),
    );
  }
}
