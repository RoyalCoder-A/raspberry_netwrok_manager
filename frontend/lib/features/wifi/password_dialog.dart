import 'package:material_ui/material_ui.dart';

import '../../models/network.dart';

/// Asks for the password of a secure Wi-Fi network. Pops with the password,
/// or `null` when cancelled. The value is never logged.
class PasswordDialog extends StatefulWidget {
  const PasswordDialog({super.key, required this.ssid});

  final String ssid;

  @override
  State<PasswordDialog> createState() => _PasswordDialogState();
}

class _PasswordDialogState extends State<PasswordDialog> {
  final _text = TextEditingController();
  String? _error;
  bool _obscure = true;

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  void _submit() {
    final error = validateWifiPassword(_text.text, required: true);
    if (error != null) {
      setState(() => _error = error);
      return;
    }
    Navigator.of(context).pop(_text.text);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.ssid),
      content: TextField(
        controller: _text,
        autofocus: true,
        obscureText: _obscure,
        autocorrect: false,
        enableSuggestions: false,
        keyboardType: TextInputType.visiblePassword,
        textInputAction: TextInputAction.done,
        decoration: InputDecoration(
          labelText: 'Password',
          errorText: _error,
          suffixIcon: IconButton(
            tooltip: _obscure ? 'Show password' : 'Hide password',
            onPressed: () => setState(() => _obscure = !_obscure),
            icon: Icon(
              _obscure ? Icons.visibility_sharp : Icons.visibility_off_sharp,
            ),
          ),
        ),
        onChanged: (_) {
          if (_error != null) setState(() => _error = null);
        },
        onSubmitted: (_) => _submit(),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(onPressed: _submit, child: const Text('Connect')),
      ],
    );
  }
}
