import 'dart:convert';
import 'dart:math';

import 'package:material_ui/material_ui.dart';

import '../../design_system/design_system.dart';
import '../../models/hotspot.dart';
import 'hotspot_controller.dart';

/// Length of a generated hotspot password.
const int generatedHotspotPasswordLength = 16;

const String _passwordAlphabet =
    'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789';

/// A random password of [generatedHotspotPasswordLength] letters and
/// digits (look-alike characters left out), from a secure source.
String generateHotspotPassword() {
  // No fallback to a predictable source for a Wi-Fi key: Android and iOS
  // always have a secure one.
  final random = Random.secure();
  return String.fromCharCodes([
    for (var i = 0; i < generatedHotspotPasswordLength; i++)
      _passwordAlphabet.codeUnitAt(random.nextInt(_passwordAlphabet.length)),
  ]);
}

/// Why [ssid] can't be a hotspot SSID, or null: 1–32 UTF-8 bytes, no
/// control characters.
String? checkHotspotSsid(String ssid) {
  if (ssid.isEmpty) return 'Enter a network name.';
  if (utf8.encode(ssid).length > 32) return 'At most 32 bytes.';
  if (ssid.runes.any((r) => r < 0x20 || r == 0x7f)) {
    return 'No control characters.';
  }
  return null;
}

/// Why [password] can't be a WPA2 passphrase, or null: 8–63 printable
/// ASCII characters, or 64 hex digits (a raw key).
String? checkHotspotPassword(String password) {
  if (password.length == 64 &&
      RegExp(r'^[0-9A-Fa-f]{64}$').hasMatch(password)) {
    return null;
  }
  if (password.length < 8 || password.length > 63) {
    return '8–63 characters.';
  }
  if (password.codeUnits.any((u) => u < 0x20 || u > 0x7e)) {
    return 'Only letters, digits, spaces and ASCII symbols.';
  }
  return null;
}

/// Sets up ([hotspot] null) or edits the hotspot of [iface]: SSID,
/// password, band and hidden SSID. Edit mode can also delete it.
///
/// The password is never logged. Saving an enabled hotspot restarts it.
class HotspotEditPage extends StatefulWidget {
  const HotspotEditPage({
    super.key,
    required this.controller,
    required this.iface,
    this.hotspot,
  });

  final HotspotController controller;
  final String iface;

  /// The config to edit, or null to set one up.
  final Hotspot? hotspot;

  @override
  State<HotspotEditPage> createState() => _HotspotEditPageState();
}

class _HotspotEditPageState extends State<HotspotEditPage> {
  final _ssid = TextEditingController();
  final _password = TextEditingController();
  HotspotBand _band = HotspotBand.ghz2_4;
  bool _hidden = false;
  bool _obscure = true;
  bool _saving = false;
  String? _error;
  String? _ssidError;
  String? _passwordError;

  bool get _isAdd => widget.hotspot == null;

  @override
  void initState() {
    super.initState();
    final h = widget.hotspot;
    if (h != null) {
      _ssid.text = h.ssid;
      _password.text = h.password;
      _band = h.band;
      _hidden = h.hidden;
    } else {
      _password.text = generateHotspotPassword();
    }
  }

  @override
  void dispose() {
    _ssid.dispose();
    _password.dispose();
    super.dispose();
  }

  void _generate() {
    setState(() {
      _password.text = generateHotspotPassword();
      _passwordError = null;
      _obscure = false;
    });
  }

  Future<void> _save() async {
    if (_saving) return;
    FocusScope.of(context).unfocus();
    final ssid = _ssid.text;
    final password = _password.text;
    setState(() {
      _error = null;
      _ssidError = checkHotspotSsid(ssid);
      _passwordError = checkHotspotPassword(password);
    });
    if (_ssidError != null || _passwordError != null) return;
    setState(() => _saving = true);
    final error = await widget.controller.configure(
      widget.iface,
      HotspotSettings(
        ssid: ssid,
        password: password,
        band: _band,
        hidden: _hidden,
      ),
    );
    if (!mounted) return;
    if (error == null) {
      Navigator.of(context).pop();
      return;
    }
    setState(() {
      _saving = false;
      _error = error;
    });
  }

  Future<void> _delete() async {
    final p = KeelPalette.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Delete the hotspot on ${widget.iface}?'),
        content: const Text(
          'The hotspot is turned off and its name, password and blocked '
          'devices are removed from the Pi.',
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
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    final error = await widget.controller.delete(widget.iface);
    if (!mounted) return;
    if (error == null) {
      Navigator.of(context).pop();
      return;
    }
    setState(() {
      _saving = false;
      _error = error;
    });
  }

  @override
  Widget build(BuildContext context) {
    final p = KeelPalette.of(context);
    final enabled = !_saving;
    final restarts = widget.hotspot?.enabled ?? false;
    return Scaffold(
      appBar: AppBar(title: Text(_isAdd ? 'Set up hotspot' : 'Hotspot')),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.only(bottom: KeelSpace.s8),
          children: [
            _Pad(
              top: KeelSpace.s4,
              child: Text(
                widget.iface,
                style: KeelText.data.copyWith(color: p.inkMuted),
              ),
            ),
            const KeelOverline('Network'),
            _Pad(
              child: TextField(
                controller: _ssid,
                enabled: enabled,
                autocorrect: false,
                textInputAction: TextInputAction.next,
                decoration: InputDecoration(
                  labelText: 'Network name (SSID)',
                  errorText: _ssidError,
                ),
              ),
            ),
            const SizedBox(height: KeelSpace.s3),
            _Pad(
              child: TextField(
                controller: _password,
                enabled: enabled,
                obscureText: _obscure,
                autocorrect: false,
                enableSuggestions: false,
                keyboardType: TextInputType.visiblePassword,
                style: KeelText.data,
                decoration: InputDecoration(
                  labelText: 'Password',
                  helperText: '8–63 characters. WPA2.',
                  errorText: _passwordError,
                  prefixIcon: const Icon(Icons.lock_sharp),
                  suffixIcon: IconButton(
                    tooltip: _obscure ? 'Show password' : 'Hide password',
                    onPressed: () => setState(() => _obscure = !_obscure),
                    icon: Icon(
                      _obscure
                          ? Icons.visibility_sharp
                          : Icons.visibility_off_sharp,
                    ),
                  ),
                ),
              ),
            ),
            _Pad(
              child: Align(
                alignment: AlignmentDirectional.centerStart,
                child: TextButton.icon(
                  style: KeelButtonSize.small,
                  onPressed: enabled ? _generate : null,
                  icon: const Icon(Icons.autorenew_sharp),
                  label: const Text(
                    'Generate',
                    semanticsLabel: 'Generate a password',
                  ),
                ),
              ),
            ),
            const KeelOverline('Band'),
            _Pad(
              child: SegmentedButton<HotspotBand>(
                style: SegmentedButton.styleFrom(
                  backgroundColor: p.surface2,
                  foregroundColor: p.ink,
                  selectedBackgroundColor: p.primary,
                  selectedForegroundColor: p.onPrimary,
                  side: BorderSide(color: p.line, width: KeelBorder.hairline),
                  shape: const RoundedRectangleBorder(
                    borderRadius: KeelRadius.brXs,
                  ),
                ),
                showSelectedIcon: false,
                expandedInsets: EdgeInsets.zero,
                segments: [
                  for (final b in HotspotBand.values)
                    ButtonSegment(value: b, label: Text(b.label)),
                ],
                selected: {_band},
                onSelectionChanged: enabled
                    ? (s) => setState(() => _band = s.first)
                    : null,
              ),
            ),
            if (_band == HotspotBand.ghz5)
              const _Pad(
                top: KeelSpace.s2,
                child: _Muted(
                  '5 GHz needs driver support and a Wi-Fi country set on the '
                  'Pi. Older devices only see 2.4 GHz.',
                ),
              ),
            const SizedBox(height: KeelSpace.s2),
            SwitchListTile(
              title: const Text('Hidden network'),
              subtitle: const Text("Devices must enter the name to join."),
              value: _hidden,
              onChanged: enabled ? (v) => setState(() => _hidden = v) : null,
            ),
            if (restarts)
              const _Pad(
                child: _Muted(
                  'Saving restarts the hotspot. Devices reconnect.',
                ),
              ),
            if (_error != null)
              _Pad(
                top: KeelSpace.s4,
                child: KeelNotice(
                  tone: KeelTone.danger,
                  title: _isAdd
                      ? "Couldn't set up the hotspot"
                      : "Couldn't save",
                  body: _error,
                ),
              ),
            _Pad(
              top: KeelSpace.s6,
              child: FilledButton(
                style: KeelButtonSize.large,
                onPressed: enabled ? _save : null,
                child: _saving
                    ? const SizedBox.square(
                        dimension: KeelSize.iconSm,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Text('Save'),
              ),
            ),
            if (!_isAdd)
              _Pad(
                top: KeelSpace.s3,
                child: TextButton(
                  style: TextButton.styleFrom(foregroundColor: p.danger),
                  onPressed: enabled ? _delete : null,
                  child: const Text('Delete hotspot'),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _Pad extends StatelessWidget {
  const _Pad({required this.child, this.top = 0});

  final Widget child;
  final double top;

  @override
  Widget build(BuildContext context) => Padding(
    padding: EdgeInsets.fromLTRB(KeelSpace.s4, top, KeelSpace.s4, 0),
    child: child,
  );
}

class _Muted extends StatelessWidget {
  const _Muted(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Text(
    text,
    style: KeelText.bodySm.copyWith(color: KeelPalette.of(context).inkMuted),
  );
}
