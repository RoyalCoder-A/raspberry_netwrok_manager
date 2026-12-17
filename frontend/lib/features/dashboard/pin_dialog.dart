import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'dashboard_controller.dart';

/// Asks for the Pi's PIN and authenticates with it.
///
/// Stays open while the PIN is rejected. Pops with `true` once the dashboard
/// moved on (PIN accepted, or a Bluetooth failure the page shows), or
/// `false` when cancelled. The PIN is never logged.
class PinDialog extends StatefulWidget {
  const PinDialog({super.key, required this.controller});

  final DashboardController controller;

  /// The backend accepts 6–16 ASCII digits.
  static String? validate(String pin) {
    if (!RegExp(r'^[0-9]{6,16}$').hasMatch(pin)) {
      return 'Enter the 6–16 digit PIN.';
    }
    return null;
  }

  @override
  State<PinDialog> createState() => _PinDialogState();
}

class _PinDialogState extends State<PinDialog> {
  final _text = TextEditingController();
  String? _localError;
  bool _closed = false;

  DashboardController get _c => widget.controller;

  @override
  void initState() {
    super.initState();
    _c.addListener(_onChanged);
  }

  @override
  void dispose() {
    _c.removeListener(_onChanged);
    _text.dispose();
    super.dispose();
  }

  bool get _busy => _c.phase == DashboardPhase.authorizing;

  void _onChanged() {
    if (!mounted) return;
    final phase = _c.phase;
    if (phase != DashboardPhase.needsPin && !_busy) {
      _close(true);
      return;
    }
    setState(() {});
  }

  void _close(bool result) {
    if (_closed) return;
    _closed = true;
    Navigator.of(context).pop(result);
  }

  Future<void> _submit() async {
    if (_busy) return;
    final pin = _text.text.trim();
    final error = PinDialog.validate(pin);
    if (error != null) {
      setState(() => _localError = error);
      return;
    }
    setState(() => _localError = null);
    final close = await _c.submitPin(pin);
    if (!mounted) return;
    if (close) {
      _close(true);
    } else {
      _text.clear();
    }
  }

  @override
  Widget build(BuildContext context) {
    final busy = _busy;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && !busy) _close(false);
      },
      child: AlertDialog(
        title: const Text('Enter PIN'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text("The PIN is in the Pi's /etc/rpi-netmgr.env."),
            const SizedBox(height: 12),
            TextField(
              controller: _text,
              autofocus: true,
              enabled: !busy,
              obscureText: true,
              keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              maxLength: 16,
              textInputAction: TextInputAction.done,
              decoration: InputDecoration(
                labelText: 'PIN',
                counterText: '',
                errorText: _localError ?? _c.pinError,
                errorMaxLines: 3,
              ),
              onChanged: (_) {
                if (_localError != null) setState(() => _localError = null);
              },
              onSubmitted: (_) => _submit(),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: busy ? null : () => _close(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: busy ? null : _submit,
            child: const Text('Unlock'),
          ),
        ],
      ),
    );
  }
}
