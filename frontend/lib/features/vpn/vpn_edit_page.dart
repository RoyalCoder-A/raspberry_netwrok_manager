import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';

import '../../design_system/design_system.dart';
import '../../models/vpn.dart';
import 'vpn_controller.dart';
import 'vpn_section.dart' show vpnStateBadge;

/// Largest config file the Pi accepts.
const int maxVpnConfigBytes = 256 * 1024;

/// Whether an OpenVPN config asks for a username and password that the Pi
/// has to supply: an `auth-user-pass` directive (bare or with a file, which
/// the Pi drops) and no inline `<auth-user-pass>` block.
bool ovpnNeedsCredentials(String text) {
  var directive = false;
  var inline = false;
  for (final raw in const LineSplitter().convert(text)) {
    var line = raw.trim();
    if (line.isEmpty || line.startsWith('#') || line.startsWith(';')) continue;
    if (line.toLowerCase().startsWith('<auth-user-pass>')) {
      inline = true;
      continue;
    }
    if (line.startsWith('--')) line = line.substring(2);
    if (line.split(RegExp(r'\s+')).first == 'auth-user-pass') directive = true;
  }
  return directive && !inline;
}

/// Adds an OpenVPN config ([config] null) or edits one: name, stored
/// credentials and an optional HTTP proxy with Basic auth. Edit mode can
/// also delete the config.
///
/// Passwords are never pre-filled (the Pi never returns them) and never
/// logged. When changing credentials or proxy auth, they're asked again.
class VpnEditPage extends StatefulWidget {
  const VpnEditPage({super.key, required this.controller, this.config});

  final VpnController controller;

  /// The config to edit, or null to add one.
  final VpnConfig? config;

  @override
  State<VpnEditPage> createState() => _VpnEditPageState();
}

class _VpnEditPageState extends State<VpnEditPage> {
  final _name = TextEditingController();
  final _user = TextEditingController();
  final _pass = TextEditingController();
  final _host = TextEditingController();
  final _port = TextEditingController();
  final _proxyUser = TextEditingController();
  final _proxyPass = TextEditingController();

  // Add mode: the picked file.
  String? _fileName;
  String? _fileText;
  String? _fileError;
  String? _autoName;
  bool _credsRequired = false;

  bool _useCreds = false;
  bool _useProxy = false;
  bool _proxyAuth = false;
  bool _obscurePass = true;
  bool _obscureProxyPass = true;

  bool _saving = false;
  String? _error;
  final Map<String, String> _fieldErrors = {};

  /// Add mode, after a successful upload.
  VpnCreated? _created;

  bool get _isAdd => widget.config == null;

  @override
  void initState() {
    super.initState();
    final c = widget.config;
    if (c != null) {
      _name.text = c.name;
      _useCreds = c.username != null;
      _user.text = c.username ?? '';
      final proxy = c.proxy;
      _useProxy = proxy != null;
      if (proxy != null) {
        _host.text = proxy.host;
        _port.text = '${proxy.port}';
        _proxyAuth = proxy.username != null;
        _proxyUser.text = proxy.username ?? '';
      }
    }
  }

  @override
  void dispose() {
    for (final t in [
      _name,
      _user,
      _pass,
      _host,
      _port,
      _proxyUser,
      _proxyPass,
    ]) {
      t.dispose();
    }
    super.dispose();
  }

  // ---------------------------------------------------------------------------
  // File

  Future<void> _pickFile() async {
    setState(() {
      _fileError = null;
      _error = null;
    });
    final PlatformFile? file;
    try {
      // Any type, then an extension check here: `.ovpn` has no reliable
      // UTI / MIME type on iOS and Android.
      file = await FilePicker.pickFile(type: FileType.any);
    } catch (e) {
      debugPrint('VpnEdit: file picker failed');
      if (mounted) {
        setState(() => _fileError = "Couldn't open the file picker.");
      }
      return;
    }
    if (file == null || !mounted) return;

    String? error;
    String? text;
    final ext = file.extension?.toLowerCase();
    if (ext != 'ovpn' && ext != 'conf') {
      error = 'Pick an OpenVPN file (.ovpn or .conf).';
    } else {
      try {
        final length = file.lengthSync() ?? await file.length();
        if (length != null && length > maxVpnConfigBytes) {
          error = 'The file is too large (max 256 KiB).';
        } else {
          final bytes = await file.readAsBytes();
          if (bytes.length > maxVpnConfigBytes) {
            error = 'The file is too large (max 256 KiB).';
          } else {
            text = utf8.decode(bytes);
            if (text.startsWith('﻿')) text = text.substring(1);
            if (text.contains('\u0000')) {
              error = "The file isn't a text file.";
            } else if (text.trim().isEmpty) {
              error = 'The file is empty.';
            }
          }
        }
      } on FormatException {
        error = "The file isn't UTF-8 text.";
      } catch (e) {
        debugPrint('VpnEdit: reading the file failed');
        error = "Couldn't read the file.";
      }
    }
    if (!mounted) return;
    if (error != null || text == null) {
      setState(() => _fileError = error ?? "Couldn't read the file.");
      return;
    }
    final configText = text;
    final fileName = file.name;
    setState(() {
      _fileName = fileName;
      _fileText = configText;
      final dot = fileName.lastIndexOf('.');
      var base = (dot > 0 ? fileName.substring(0, dot) : fileName).trim();
      base = String.fromCharCodes(
        base.runes.where((r) => r >= 0x20 && r != 0x7f).take(64),
      );
      // Keep a name the user typed.
      if (_name.text.trim().isEmpty || _name.text == _autoName) {
        _name.text = base;
        _autoName = base;
      }
      _credsRequired = ovpnNeedsCredentials(configText);
      _useCreds = _credsRequired;
      if (!_credsRequired) {
        _user.clear();
        _pass.clear();
      }
      _fieldErrors.remove('name');
    });
  }

  // ---------------------------------------------------------------------------
  // Validation

  static bool _hasControl(String s) =>
      s.runes.any((r) => r < 0x20 || r == 0x7f);

  String? _checkName(String name) {
    if (name.isEmpty) return 'Enter a name.';
    if (name.runes.length > 64) return 'At most 64 characters.';
    if (_hasControl(name)) return 'No control characters.';
    return null;
  }

  static String? _checkSecret(String s, String what) {
    if (s.isEmpty) return 'Enter the $what.';
    if (s.length > 256) return 'At most 256 characters.';
    if (_hasControl(s)) return 'No control characters or line breaks.';
    return null;
  }

  static String? _checkHost(String host) {
    if (host.isEmpty) return 'Enter the proxy host.';
    if (InternetAddress.tryParse(host) != null) return null;
    if (host.length > 253 || !RegExp(r'^[A-Za-z0-9.-]+$').hasMatch(host)) {
      return 'Enter a host name or IP address.';
    }
    return null;
  }

  static String? _checkPort(String port) {
    final v = int.tryParse(port);
    if (v == null || v < 1 || v > 65535) return 'Enter a port (1-65535).';
    return null;
  }

  void _check(String field, String? error) {
    if (error != null) _fieldErrors[field] = error;
  }

  /// Proxy settings from the form; fills [_fieldErrors].
  VpnProxySettings? _proxySettings() {
    final host = _host.text.trim();
    final port = _port.text.trim();
    _check('host', _checkHost(host));
    _check('port', _checkPort(port));
    if (_proxyAuth) {
      _check('proxyUser', _checkSecret(_proxyUser.text, 'proxy username'));
      _check('proxyPass', _checkSecret(_proxyPass.text, 'proxy password'));
    }
    if (_fieldErrors.isNotEmpty) return null;
    return VpnProxySettings(
      host: host,
      port: int.parse(port),
      username: _proxyAuth ? _proxyUser.text : null,
      password: _proxyAuth ? _proxyPass.text : null,
    );
  }

  VpnCredentials? _credentials() {
    _check('user', _checkSecret(_user.text, 'username'));
    _check('pass', _checkSecret(_pass.text, 'password'));
    if (_fieldErrors.containsKey('user') || _fieldErrors.containsKey('pass')) {
      return null;
    }
    return VpnCredentials(username: _user.text, password: _pass.text);
  }

  // ---------------------------------------------------------------------------
  // Save / delete

  Future<void> _save() async {
    if (_saving) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _fieldErrors.clear();
      _error = null;
    });
    if (_isAdd) {
      await _add();
    } else {
      await _update(widget.config!);
    }
  }

  Future<void> _add() async {
    final text = _fileText;
    if (text == null) {
      setState(() => _fileError = 'Pick an OpenVPN config file.');
      return;
    }
    final name = _name.text.trim();
    _check('name', _checkName(name));
    final credentials = _useCreds ? _credentials() : null;
    final proxy = _useProxy ? _proxySettings() : null;
    if (_fieldErrors.isNotEmpty) {
      setState(() {});
      return;
    }
    setState(() => _saving = true);
    final result = await widget.controller.create(
      VpnCreate(
        name: name,
        config: text,
        credentials: credentials,
        proxy: proxy,
      ),
    );
    if (!mounted) return;
    setState(() {
      _saving = false;
      _error = result.error;
      final created = result.created;
      if (created != null) {
        _created = created;
        _pass.clear();
        _proxyPass.clear();
      }
    });
  }

  Future<void> _update(VpnConfig config) async {
    final name = _name.text.trim();
    _check('name', _checkName(name));

    // Credentials.
    var setCredentials = false;
    VpnCredentials? credentials;
    final hadCreds = config.username != null;
    if (!_useCreds && hadCreds) {
      setCredentials = true;
    } else if (_useCreds &&
        (!hadCreds || _user.text != config.username || _pass.text.isNotEmpty)) {
      setCredentials = true;
      credentials = _credentials();
    }

    // Proxy: an object replaces the old one completely.
    var setProxy = false;
    VpnProxySettings? proxy;
    final old = config.proxy;
    if (!_useProxy && old != null) {
      setProxy = true;
    } else if (_useProxy) {
      final changed =
          old == null ||
          _host.text.trim() != old.host ||
          _port.text.trim() != '${old.port}' ||
          _proxyAuth != (old.username != null) ||
          (_proxyAuth &&
              (_proxyUser.text != old.username || _proxyPass.text.isNotEmpty));
      if (changed) {
        setProxy = true;
        proxy = _proxySettings();
      }
    }

    if (_fieldErrors.isNotEmpty) {
      setState(() {});
      return;
    }
    final update = VpnUpdate(
      name: name == config.name ? null : name,
      setCredentials: setCredentials,
      credentials: credentials,
      setProxy: setProxy,
      proxy: proxy,
    );
    if (update.isEmpty) {
      Navigator.of(context).pop();
      return;
    }
    setState(() => _saving = true);
    final error = await widget.controller.update(config.id, update);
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

  Future<void> _delete(VpnConfig config) async {
    final p = KeelPalette.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Delete ${config.name}?'),
        content: const Text(
          'The tunnel is disconnected and the config, credentials and proxy '
          'settings are removed from the Pi.',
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
    final error = await widget.controller.delete(config.id);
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

  // ---------------------------------------------------------------------------
  // UI

  @override
  Widget build(BuildContext context) {
    final created = _created;
    return Scaffold(
      appBar: AppBar(title: Text(_isAdd ? 'Add VPN' : 'Edit VPN')),
      body: SafeArea(
        child: created != null
            ? _CreatedView(created: created)
            : ListView(
                padding: const EdgeInsets.only(bottom: KeelSpace.s8),
                children: _form(context),
              ),
      ),
    );
  }

  List<Widget> _form(BuildContext context) {
    final p = KeelPalette.of(context);
    final config = widget.config;
    final enabled = !_saving;
    final showCreds = _isAdd ? _credsRequired : config?.username != null;
    return [
      if (config != null)
        _StateHeader(controller: widget.controller, config: config),
      if (_isAdd) ...[
        const KeelOverline('Config file'),
        _Pad(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                _fileName ?? 'No file picked',
                style: KeelText.data.copyWith(
                  color: _fileName == null ? p.inkMuted : p.ink,
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              const SizedBox(height: KeelSpace.s2),
              OutlinedButton.icon(
                style: KeelButtonSize.small,
                onPressed: enabled ? _pickFile : null,
                icon: const Icon(Icons.upload_file_sharp),
                label: Text(_fileName == null ? 'Pick file' : 'Pick another'),
              ),
              if (_fileError != null) ...[
                const SizedBox(height: KeelSpace.s2),
                KeelNotice(tone: KeelTone.danger, title: _fileError!),
              ],
            ],
          ),
        ),
      ],
      const KeelOverline('Name'),
      _Pad(
        child: TextField(
          controller: _name,
          enabled: enabled,
          maxLength: 64,
          textInputAction: TextInputAction.next,
          decoration: InputDecoration(
            labelText: 'Name',
            errorText: _fieldErrors['name'],
            counterText: '',
          ),
        ),
      ),
      if (showCreds) ...[
        const KeelOverline('Credentials'),
        if (!_isAdd)
          SwitchListTile(
            title: const Text('Username and password'),
            value: _useCreds,
            onChanged: enabled ? (v) => setState(() => _useCreds = v) : null,
          )
        else
          const _Pad(
            child: _Muted('This config asks for a username and password.'),
          ),
        if (_useCreds)
          _Pad(
            child: Column(
              children: [
                TextField(
                  controller: _user,
                  enabled: enabled,
                  autocorrect: false,
                  enableSuggestions: false,
                  textInputAction: TextInputAction.next,
                  decoration: InputDecoration(
                    labelText: 'Username',
                    errorText: _fieldErrors['user'],
                  ),
                ),
                const SizedBox(height: KeelSpace.s3),
                _PasswordField(
                  controller: _pass,
                  enabled: enabled,
                  label: 'Password',
                  hint: _isAdd ? null : 'Enter again to change',
                  error: _fieldErrors['pass'],
                  obscure: _obscurePass,
                  onToggleObscure: () =>
                      setState(() => _obscurePass = !_obscurePass),
                ),
              ],
            ),
          ),
      ],
      const KeelOverline('HTTP proxy'),
      SwitchListTile(
        title: const Text('Connect through an HTTP proxy'),
        subtitle: const Text('The config must use TCP.'),
        value: _useProxy,
        onChanged: enabled ? (v) => setState(() => _useProxy = v) : null,
      ),
      if (_useProxy) ...[
        _Pad(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                flex: 3,
                child: TextField(
                  controller: _host,
                  enabled: enabled,
                  autocorrect: false,
                  enableSuggestions: false,
                  keyboardType: TextInputType.url,
                  textInputAction: TextInputAction.next,
                  decoration: InputDecoration(
                    labelText: 'Host',
                    errorText: _fieldErrors['host'],
                  ),
                ),
              ),
              const SizedBox(width: KeelSpace.s3),
              Expanded(
                child: TextField(
                  controller: _port,
                  enabled: enabled,
                  keyboardType: TextInputType.number,
                  textInputAction: TextInputAction.next,
                  decoration: InputDecoration(
                    labelText: 'Port',
                    errorText: _fieldErrors['port'],
                  ),
                ),
              ),
            ],
          ),
        ),
        SwitchListTile(
          title: const Text('Basic auth'),
          value: _proxyAuth,
          onChanged: enabled ? (v) => setState(() => _proxyAuth = v) : null,
        ),
        if (_proxyAuth)
          _Pad(
            child: Column(
              children: [
                TextField(
                  controller: _proxyUser,
                  enabled: enabled,
                  autocorrect: false,
                  enableSuggestions: false,
                  textInputAction: TextInputAction.next,
                  decoration: InputDecoration(
                    labelText: 'Proxy username',
                    errorText: _fieldErrors['proxyUser'],
                  ),
                ),
                const SizedBox(height: KeelSpace.s3),
                _PasswordField(
                  controller: _proxyPass,
                  enabled: enabled,
                  label: 'Proxy password',
                  hint: _isAdd || config?.proxy?.username == null
                      ? null
                      : 'Enter again to change the proxy',
                  error: _fieldErrors['proxyPass'],
                  obscure: _obscureProxyPass,
                  onToggleObscure: () =>
                      setState(() => _obscureProxyPass = !_obscureProxyPass),
                ),
              ],
            ),
          ),
      ],
      if (_error != null)
        Padding(
          padding: const EdgeInsets.fromLTRB(
            KeelSpace.s4,
            KeelSpace.s4,
            KeelSpace.s4,
            0,
          ),
          child: KeelNotice(
            tone: KeelTone.danger,
            title: _isAdd ? "Couldn't add the VPN" : "Couldn't save",
            body: _error,
          ),
        ),
      Padding(
        padding: const EdgeInsets.fromLTRB(
          KeelSpace.s4,
          KeelSpace.s6,
          KeelSpace.s4,
          0,
        ),
        child: FilledButton(
          style: KeelButtonSize.large,
          onPressed: enabled ? _save : null,
          child: _saving
              ? const SizedBox.square(
                  dimension: KeelSize.iconSm,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : Text(_isAdd ? 'Upload' : 'Save'),
        ),
      ),
      if (config != null)
        Padding(
          padding: const EdgeInsets.fromLTRB(
            KeelSpace.s4,
            KeelSpace.s3,
            KeelSpace.s4,
            0,
          ),
          child: TextButton(
            style: TextButton.styleFrom(foregroundColor: p.danger),
            onPressed: enabled ? () => _delete(config) : null,
            child: const Text('Delete VPN'),
          ),
        ),
    ];
  }
}

/// Live state of the edited config (follows the controller's polling).
class _StateHeader extends StatelessWidget {
  const _StateHeader({required this.controller, required this.config});

  final VpnController controller;
  final VpnConfig config;

  @override
  Widget build(BuildContext context) {
    final p = KeelPalette.of(context);
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final v = controller.configs.firstWhere(
          (c) => c.id == config.id,
          orElse: () => config,
        );
        final (tone, label) = vpnStateBadge(v.state);
        return Padding(
          padding: const EdgeInsets.fromLTRB(
            KeelSpace.s4,
            KeelSpace.s4,
            KeelSpace.s4,
            0,
          ),
          child: Row(
            children: [
              KeelBadge(tone: tone, label: label, showDot: true),
              const SizedBox(width: KeelSpace.s3),
              Expanded(
                child: Text(
                  [v.device, if (v.ipv4 != null) v.ipv4!].join(' · '),
                  style: KeelText.dataSm.copyWith(color: p.inkMuted),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// After an upload: the new config and the directives the Pi dropped.
class _CreatedView extends StatelessWidget {
  const _CreatedView({required this.created});

  final VpnCreated created;

  @override
  Widget build(BuildContext context) {
    final ignored = created.ignored;
    return ListView(
      padding: const EdgeInsets.all(KeelSpace.s4),
      children: [
        KeelNotice(
          tone: KeelTone.success,
          title: 'Added ${created.config.name}',
          body: 'Switch it on in the VPN list to connect.',
        ),
        if (ignored.isNotEmpty) ...[
          const SizedBox(height: KeelSpace.s3),
          KeelNotice(
            tone: KeelTone.signal,
            title:
                'The Pi ignored ${ignored.length} '
                '${ignored.length == 1 ? 'directive' : 'directives'}',
            body:
                'They change the default route or DNS, run scripts, or are '
                'set by the Pi itself:\n${ignored.join('\n')}',
          ),
        ],
        const SizedBox(height: KeelSpace.s6),
        FilledButton(
          style: KeelButtonSize.large,
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Done'),
        ),
      ],
    );
  }
}

class _PasswordField extends StatelessWidget {
  const _PasswordField({
    required this.controller,
    required this.enabled,
    required this.label,
    required this.hint,
    required this.error,
    required this.obscure,
    required this.onToggleObscure,
  });

  final TextEditingController controller;
  final bool enabled;
  final String label;
  final String? hint;
  final String? error;
  final bool obscure;
  final VoidCallback onToggleObscure;

  @override
  Widget build(BuildContext context) => TextField(
    controller: controller,
    enabled: enabled,
    obscureText: obscure,
    autocorrect: false,
    enableSuggestions: false,
    keyboardType: TextInputType.visiblePassword,
    textInputAction: TextInputAction.next,
    decoration: InputDecoration(
      labelText: label,
      helperText: hint,
      errorText: error,
      suffixIcon: IconButton(
        tooltip: obscure ? 'Show password' : 'Hide password',
        onPressed: onToggleObscure,
        icon: Icon(
          obscure ? Icons.visibility_sharp : Icons.visibility_off_sharp,
        ),
      ),
    ),
  );
}

class _Pad extends StatelessWidget {
  const _Pad({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: KeelSpace.s4),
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
