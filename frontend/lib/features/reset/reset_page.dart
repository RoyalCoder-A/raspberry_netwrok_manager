import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../api/pi_api_client.dart';
import '../../design_system/design_system.dart';
import '../../models/reset.dart';
import 'reset_controller.dart';

/// Title of a reset category.
String resetCategoryTitle(ResetCategory c) => switch (c) {
  ResetCategory.routes => 'Routes',
  ResetCategory.hotspots => 'Hotspots',
  ResetCategory.vpns => 'VPNs',
  ResetCategory.free => 'Freed interfaces',
  ResetCategory.wifi => 'Wi-Fi networks',
  ResetCategory.forwarding => 'Forwarding',
};

/// One-line explanation of a reset category.
String _explanation(ResetCategory c) => switch (c) {
  ResetCategory.routes =>
    "Deletes every route and clears the Pi's routing rules.",
  ResetCategory.hotspots => 'Turns off and deletes every hotspot.',
  ResetCategory.vpns =>
    'Disconnects and deletes every VPN config and its credentials.',
  ResetCategory.free => 'Lets every freed interface autoconnect again.',
  ResetCategory.wifi => 'Deletes the Wi-Fi networks joined through this app.',
  ResetCategory.forwarding =>
    'Restores IP forwarding and reverse path filtering.',
};

/// Badge tone and label of a category result.
(KeelTone, String) resetStatusBadge(ResetStatus s) => switch (s) {
  ResetStatus.ok => (KeelTone.success, 'OK'),
  ResetStatus.partial => (KeelTone.warning, 'Partial'),
  ResetStatus.failed => (KeelTone.danger, 'Failed'),
  ResetStatus.skipped => (KeelTone.neutral, 'Skipped'),
};

/// Resets the Pi: pick categories (all checked), confirm, follow the
/// progress, then read the report per category. Attaches to a reset that
/// already runs when opened.
///
/// HTTP only: [client] returns the dashboard's HTTP client, or null over
/// BLE (the page then shows a hint). Pops with `true` from "Done".
class ResetPage extends StatefulWidget {
  const ResetPage({
    super.key,
    required this.client,
    required this.refreshToken,
    this.pollInterval = const Duration(seconds: 1),
    this.pollTimeout = const Duration(minutes: 5),
  });

  final PiApiClient? Function() client;
  final Future<bool> Function() refreshToken;
  final Duration pollInterval;
  final Duration pollTimeout;

  @override
  State<ResetPage> createState() => _ResetPageState();
}

class _ResetPageState extends State<ResetPage> {
  late final ResetController _controller = ResetController(
    client: widget.client,
    refreshToken: widget.refreshToken,
    pollInterval: widget.pollInterval,
    pollTimeout: widget.pollTimeout,
  );

  static const _padding = EdgeInsets.fromLTRB(
    KeelSpace.s4,
    KeelSpace.s2,
    KeelSpace.s4,
    0,
  );

  @override
  void initState() {
    super.initState();
    unawaited(_controller.open());
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _confirmAndStart() async {
    final c = _controller;
    if (!c.canStart) return;
    final p = KeelPalette.of(context);
    final chosen = [
      for (final cat in ResetCategory.values)
        if (c.selection.has(cat)) resetCategoryTitle(cat),
    ];
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Reset this Pi?'),
        content: Text(
          'This reverts everything the app changed in: ${chosen.join(', ')}. '
          "It can't be undone.",
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: p.danger,
              foregroundColor: p.onDanger,
            ),
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Reset'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await _controller.start();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _controller,
      builder: (context, _) {
        final c = _controller;
        return Scaffold(
          appBar: AppBar(title: const Text('Reset Pi')),
          body: SafeArea(
            child: ListView(
              children: [
                ...switch (c.view) {
                  ResetView.loading => [
                    const Padding(
                      padding: EdgeInsets.all(KeelSpace.s8),
                      child: Center(child: CircularProgressIndicator()),
                    ),
                  ],
                  ResetView.form => _form(c),
                  ResetView.running => _running(c),
                  ResetView.finished => _finished(c),
                },
                const SizedBox(height: KeelSpace.s8),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget? _errorNotice(ResetController c, String title) => c.error == null
      ? null
      : Padding(
          padding: _padding,
          child: KeelNotice(tone: KeelTone.danger, title: title, body: c.error),
        );

  // ---------------------------------------------------------------------------
  // Form

  List<Widget> _form(ResetController c) {
    final p = KeelPalette.of(context);
    final last = c.state;
    final lastReport = last?.phase == ResetPhase.done ? last?.report : null;
    final enabled = c.available && !c.starting;
    return [
      if (!c.available)
        const Padding(
          padding: _padding,
          child: KeelNotice(
            tone: KeelTone.signal,
            title: "Reset needs the Pi's network",
            body:
                'Put this phone on the same network as the Pi to reset it. '
                "Bluetooth can't run a reset.",
          ),
        ),
      ?_errorNotice(c, "Couldn't reset the Pi"),
      Padding(
        padding: const EdgeInsets.fromLTRB(
          KeelSpace.s4,
          KeelSpace.s4,
          KeelSpace.s4,
          0,
        ),
        child: Text(
          'Reverts what this app changed on the Pi. The API token and the '
          'phones paired over Bluetooth are kept.',
          style: KeelText.bodySm.copyWith(color: p.inkMuted),
        ),
      ),
      const KeelOverline('What to reset'),
      KeelList(
        leadInset: false,
        children: [
          for (final cat in ResetCategory.values)
            _CategoryCheckbox(
              key: ValueKey('reset-${cat.name}'),
              category: cat,
              value: c.selection.has(cat),
              enabled:
                  enabled &&
                  (cat != ResetCategory.forwarding || c.selection.routes),
              onChanged: (on) => c.toggle(cat, on),
            ),
        ],
      ),
      Padding(
        padding: const EdgeInsets.fromLTRB(
          KeelSpace.s4,
          KeelSpace.s4,
          KeelSpace.s4,
          0,
        ),
        child: FilledButton(
          key: const ValueKey('reset-start'),
          style: FilledButton.styleFrom(
            backgroundColor: p.danger,
            foregroundColor: p.onDanger,
          ).merge(KeelButtonSize.large),
          onPressed: c.canStart ? _confirmAndStart : null,
          child: Text(c.starting ? 'Starting…' : 'Reset Pi…'),
        ),
      ),
      if (c.available && !c.selection.valid)
        const Padding(
          padding: EdgeInsets.only(top: KeelSpace.s2),
          child: _Hint('Check at least one category.'),
        ),
      if (lastReport != null) ...[
        KeelOverline(
          last?.finishedAt == null
              ? 'Last reset'
              : 'Last reset · ${_shortTime(last!.finishedAt!)}',
        ),
        _ReportList(report: lastReport),
      ],
    ];
  }

  // ---------------------------------------------------------------------------
  // Running

  List<Widget> _running(ResetController c) {
    final step = c.step;
    final request = c.state?.request;
    final steps = [
      for (final cat in ResetCategory.values)
        if (request == null || request.has(cat)) cat,
    ];
    final current = step == null ? -1 : steps.indexOf(step);
    return [
      Padding(
        padding: const EdgeInsets.fromLTRB(
          KeelSpace.s4,
          KeelSpace.s4,
          KeelSpace.s4,
          0,
        ),
        child: KeelStatus(
          tone: KeelTone.signal,
          label: step == null
              ? 'Resetting…'
              : 'Resetting ${resetCategoryTitle(step).toLowerCase()}…',
        ),
      ),
      if (!c.timedOut)
        const Padding(
          padding: EdgeInsets.all(KeelSpace.s4),
          child: LinearProgressIndicator(),
        ),
      if (c.timedOut)
        Padding(
          padding: _padding,
          child: const KeelNotice(
            tone: KeelTone.warning,
            title: 'The reset is taking long',
            body: 'It may still run on the Pi. Check again in a moment.',
          ),
        ),
      ?_errorNotice(c, "Couldn't read the reset's progress"),
      if (c.timedOut)
        Padding(
          padding: const EdgeInsets.fromLTRB(
            KeelSpace.s4,
            KeelSpace.s3,
            KeelSpace.s4,
            0,
          ),
          child: Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton(
              style: KeelButtonSize.small,
              onPressed: c.checkAgain,
              child: const Text('Check again'),
            ),
          ),
        ),
      const KeelOverline('Steps'),
      KeelList(
        leadInset: false,
        children: [
          for (final (i, cat) in steps.indexed)
            KeelListRow(
              key: ValueKey('reset-step-${cat.name}'),
              title: resetCategoryTitle(cat),
              trailing: i == current
                  ? const SizedBox.square(
                      dimension: KeelSize.iconMd,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : current >= 0 && i < current
                  ? const KeelBadge(tone: KeelTone.success, label: 'Done')
                  : const KeelBadge(tone: KeelTone.neutral, label: 'Waiting'),
            ),
        ],
      ),
      const SizedBox(height: KeelSpace.s3),
      const _Hint(
        'You can leave this page: the reset goes on on the Pi. Other changes '
        'are refused until it finishes.',
      ),
    ];
  }

  // ---------------------------------------------------------------------------
  // Finished

  List<Widget> _finished(ResetController c) {
    final report = c.report;
    final ok = report?.succeeded ?? false;
    return [
      Padding(
        padding: _padding,
        child: report == null
            ? const KeelNotice(
                tone: KeelTone.warning,
                title: 'The reset ended without a report',
                body:
                    "The Pi's service may have restarted. Check the "
                    'dashboard.',
              )
            : KeelNotice(
                tone: ok ? KeelTone.success : KeelTone.warning,
                title: ok
                    ? 'The Pi was reset'
                    : 'The reset finished with errors',
                body: ok
                    ? null
                    : 'Some categories failed. Read the details below.',
              ),
      ),
      if (report != null) ...[
        const KeelOverline('Report'),
        _ReportList(report: report),
      ],
      Padding(
        padding: const EdgeInsets.fromLTRB(
          KeelSpace.s4,
          KeelSpace.s4,
          KeelSpace.s4,
          0,
        ),
        child: FilledButton(
          key: const ValueKey('reset-done'),
          style: KeelButtonSize.large,
          onPressed: () => Navigator.of(context).pop(true),
          child: const Text('Done'),
        ),
      ),
    ];
  }

  /// `YYYY-MM-DD HH:MM` in local time, or the raw text if it doesn't parse.
  static String _shortTime(String rfc3339) {
    final t = DateTime.tryParse(rfc3339)?.toLocal();
    if (t == null) return rfc3339;
    String two(int n) => n.toString().padLeft(2, '0');
    return '${t.year}-${two(t.month)}-${two(t.day)} '
        '${two(t.hour)}:${two(t.minute)}';
  }
}

class _CategoryCheckbox extends StatelessWidget {
  const _CategoryCheckbox({
    super.key,
    required this.category,
    required this.value,
    required this.enabled,
    required this.onChanged,
  });

  final ResetCategory category;
  final bool value;
  final bool enabled;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final p = KeelPalette.of(context);
    final note = switch (category) {
      ResetCategory.wifi =>
        'Networks in use are kept so the Pi stays reachable.',
      ResetCategory.forwarding =>
        'Only restored if the original values are known. Needs Routes.',
      _ => null,
    };
    return CheckboxListTile(
      value: value,
      onChanged: enabled ? (v) => onChanged(v ?? false) : null,
      controlAffinity: ListTileControlAffinity.leading,
      title: Text(
        resetCategoryTitle(category),
        style: KeelText.bodyLg.copyWith(color: p.ink),
      ),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            _explanation(category),
            style: KeelText.bodySm.copyWith(color: p.inkMuted),
          ),
          if (note != null)
            Text(note, style: KeelText.bodySm.copyWith(color: p.ink)),
        ],
      ),
    );
  }
}

class _ReportList extends StatelessWidget {
  const _ReportList({required this.report});

  final ResetReport report;

  @override
  Widget build(BuildContext context) {
    if (report.categories.isEmpty) {
      return const _Hint('Nothing was reset.');
    }
    return KeelList(
      leadInset: false,
      children: [
        for (final r in report.categories)
          _ReportRow(
            key: ValueKey('reset-result-${r.category.name}'),
            result: r,
          ),
      ],
    );
  }
}

class _ReportRow extends StatelessWidget {
  const _ReportRow({super.key, required this.result});

  final CategoryResult result;

  @override
  Widget build(BuildContext context) {
    final p = KeelPalette.of(context);
    final r = result;
    final (tone, label) = resetStatusBadge(r.status);
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: KeelSpace.s4,
        vertical: KeelSpace.s3,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  resetCategoryTitle(r.category),
                  style: KeelText.bodyLg.copyWith(color: p.ink),
                ),
                if (r.detail != null)
                  Text(
                    r.detail!,
                    style: KeelText.bodySm.copyWith(color: p.ink),
                  ),
                Text(
                  'Removed: ${r.removed}',
                  style: KeelText.dataSm.copyWith(color: p.inkMuted),
                ),
              ],
            ),
          ),
          const SizedBox(width: KeelSpace.s3),
          KeelBadge(tone: tone, label: label),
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
      child: Text(text, style: KeelText.bodySm.copyWith(color: p.inkMuted)),
    );
  }
}
