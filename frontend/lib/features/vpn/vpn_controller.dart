import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../api/pi_api_client.dart';
import '../../models/vpn.dart';

/// Maximum number of configs the Pi stores.
const int maxVpnConfigs = 16;

/// Result of [VpnController.create]: the upload, or a user-facing error.
typedef VpnCreateResult = ({VpnCreated? created, String? error});

/// OpenVPN configs of one Pi, over HTTP only.
///
/// [client] returns the dashboard's current HTTP client, or null when the
/// Pi is managed over BLE (no VPN management then). Call [sync] whenever
/// that may have changed; it loads when a (new) client appears.
///
/// While any config is `connecting`, [load] repeats every [pollInterval],
/// for at most [pollTimeout] per series. Every action and every [load]
/// (reload, retry) starts a new series; poll ticks don't.
/// Nothing runs or notifies after [dispose].
class VpnController extends ChangeNotifier {
  VpnController({
    required PiApiClient? Function() client,
    required this._refreshToken,
    this.pollInterval = const Duration(seconds: 2),
    this.pollTimeout = const Duration(seconds: 60),
  }) : _clientOf = client;

  final PiApiClient? Function() _clientOf;
  final Future<bool> Function() _refreshToken;
  final Duration pollInterval;
  final Duration pollTimeout;

  VpnList? _list;
  bool _loading = false;
  String? _error;
  final Set<int> _busy = {};
  PiApiClient? _lastClient;
  Timer? _pollTimer;
  DateTime? _pollDeadline;
  int _generation = 0;
  bool _disposed = false;

  /// Whether VPNs can be managed now (HTTP client present).
  bool get available => _clientOf() != null;

  /// Latest list, or null before the first successful load.
  VpnList? get list => _list;

  List<VpnConfig> get configs => _list?.configs ?? const [];

  /// True while a [load] runs.
  bool get loading => _loading;

  /// Why the last [load] failed, or null.
  String? get error => _error;

  /// Whether an action runs on config [id].
  bool isBusy(int id) => _busy.contains(id);

  bool get canAdd => configs.length < maxVpnConfigs;

  /// Follows the dashboard's client: loads when a new one appears, stops
  /// polling and forgets the list when it goes away (BLE only).
  void sync() {
    if (_disposed) return;
    final client = _clientOf();
    if (identical(client, _lastClient)) return;
    _lastClient = client;
    if (client == null) {
      _generation++;
      _stopPolling();
      _list = null;
      _error = null;
      _loading = false;
      _notify();
      return;
    }
    unawaited(load());
  }

  /// `GET /vpn`. Errors end up in [error]; the last list stays shown.
  ///
  /// For callers outside the poll timer (reload, retry, new client, after an
  /// action): starts a new polling series, so polling resumes after an
  /// expired one if something is still connecting.
  Future<void> load() {
    _pollDeadline = null;
    return _load();
  }

  /// One fetch; poll timer ticks call this directly and keep the deadline.
  Future<void> _load() async {
    if (_disposed || _clientOf() == null) return;
    final generation = ++_generation;
    _pollTimer?.cancel();
    _pollTimer = null;
    _loading = true;
    _notify();
    try {
      final list = await _call((c) => c.listVpn());
      if (_stale(generation)) return;
      _list = list;
      _error = null;
    } on PiApiException catch (e) {
      if (_stale(generation)) return;
      debugPrint('Vpn: list failed (${e.kind.name})');
      _error = e.kind == PiApiErrorKind.notFound
          ? "This Pi's software doesn't support VPNs. Update it."
          : vpnErrorText(e);
    }
    _loading = false;
    _schedulePoll();
    _notify();
  }

  /// Connects [id] (kept up across reboots). Returns a user-facing error,
  /// or null.
  Future<String?> connect(int id) =>
      _action(id, (c) => c.connectVpn(id), 'connect');

  /// Disconnects [id] (kept down). Returns a user-facing error, or null.
  Future<String?> disconnect(int id) =>
      _action(id, (c) => c.disconnectVpn(id), 'disconnect');

  /// Renames or changes credentials / proxy of [id].
  Future<String?> update(int id, VpnUpdate update) =>
      _action(id, (c) => c.updateVpn(id, update), 'update');

  /// Deletes [id].
  Future<String?> delete(int id) => _action(id, (c) async {
    await c.deleteVpn(id);
    return null;
  }, 'delete');

  /// Uploads a new config.
  Future<VpnCreateResult> create(VpnCreate request) async {
    if (_disposed) return (created: null, error: null);
    if (_clientOf() == null) {
      return (created: null, error: _noHttpText);
    }
    try {
      final created = await _call((c) => c.createVpn(request));
      unawaited(load());
      return (created: created, error: null);
    } on PiApiException catch (e) {
      debugPrint('Vpn: create failed (${e.kind.name})');
      return (created: null, error: vpnErrorText(e));
    }
  }

  Future<String?> _action(
    int id,
    Future<VpnConfig?> Function(PiApiClient c) op,
    String what,
  ) async {
    if (_disposed || _busy.contains(id)) return null;
    if (_clientOf() == null) return _noHttpText;
    // Drops in-flight loads: they may predate this action.
    _generation++;
    _busy.add(id);
    _notify();
    String? error;
    try {
      final config = await _call(op);
      if (config != null) _replace(config);
    } on PiApiException catch (e) {
      debugPrint('Vpn: $what failed (${e.kind.name})');
      error = vpnErrorText(e);
    } finally {
      _busy.remove(id);
    }
    if (_disposed) return error;
    // A new polling series for the result.
    await load();
    return error;
  }

  void _replace(VpnConfig config) {
    final list = _list;
    if (list == null) return;
    _list = VpnList(
      openvpnInstalled: list.openvpnInstalled,
      configs: List.unmodifiable([
        for (final c in list.configs) c.id == config.id ? config : c,
      ]),
    );
  }

  /// Runs [op] with the current client; on a 401 refreshes the token once
  /// and retries with the new client.
  Future<T> _call<T>(Future<T> Function(PiApiClient c) op) async {
    try {
      return await op(_requireClient());
    } on PiApiException catch (e) {
      if (e.kind != PiApiErrorKind.unauthorized) rethrow;
      if (_disposed || !await _refreshToken()) rethrow;
      return await op(_requireClient());
    }
  }

  PiApiClient _requireClient() =>
      _clientOf() ??
      (throw const PiApiException(PiApiErrorKind.unreachable, 'No network.'));

  void _schedulePoll() {
    if (_disposed) return;
    final connecting = configs.any((c) => c.isConnecting);
    if (!connecting || _clientOf() == null) {
      _stopPolling();
      return;
    }
    final now = DateTime.now();
    final deadline = _pollDeadline ??= now.add(pollTimeout);
    if (!now.isBefore(deadline)) {
      // Gave up on this series; an action or reload starts a new one.
      _pollTimer?.cancel();
      _pollTimer = null;
      return;
    }
    _pollTimer?.cancel();
    _pollTimer = Timer(pollInterval, () {
      _pollTimer = null;
      unawaited(_load());
    });
  }

  void _stopPolling() {
    _pollTimer?.cancel();
    _pollTimer = null;
    _pollDeadline = null;
  }

  bool _stale(int generation) => _disposed || generation != _generation;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _pollTimer?.cancel();
    _pollTimer = null;
    super.dispose();
  }
}

const String _noHttpText =
    "VPNs are managed over the Pi's network. Put this phone on its network.";

/// Short user-facing text for a failed VPN request. Uses the server's own
/// message where it explains the problem (rejected config line, duplicate
/// name, ...); those never contain secrets.
String vpnErrorText(PiApiException e) {
  if (isResetInProgress(e)) return resetInProgressText;
  final detail = _serverDetail(e.message);
  return switch (e.kind) {
    PiApiErrorKind.unauthorized =>
      "The Pi rejected the app's API token. Reload and retry.",
    // 409s: the client maps every one that isn't the free rule to busy;
    // the server's prefix tells a real conflict apart.
    PiApiErrorKind.busy || PiApiErrorKind.conflict =>
      e.message.toLowerCase().startsWith('conflict:')
          ? detail
          : 'Another change to this VPN is running. Wait and retry.',
    PiApiErrorKind.notFound => 'This VPN is gone from the Pi. Reload.',
    PiApiErrorKind.invalid => detail,
    PiApiErrorKind.unavailable =>
      "systemd or OpenVPN isn't available on the Pi. Install openvpn and "
          'retry.',
    PiApiErrorKind.unreachable =>
      "Can't reach the Pi. Check this phone's network and retry.",
    PiApiErrorKind.protocol => "The Pi sent an unexpected answer. Retry.",
  };
}

/// The server's `{"error"}` text without the core's kind prefix
/// (`invalid input: `, `conflict: `, ...), as a sentence.
String _serverDetail(String message) {
  var m = message.trim();
  const prefixes = ['invalid input:', 'conflict:', 'busy:', 'not found:'];
  for (final p in prefixes) {
    if (m.toLowerCase().startsWith(p)) {
      m = m.substring(p.length).trim();
      break;
    }
  }
  if (m.isEmpty) return 'The Pi refused the request.';
  m = m[0].toUpperCase() + m.substring(1);
  return m.endsWith('.') ? m : '$m.';
}
