import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../api/pi_api_client.dart';
import '../../models/hotspot.dart';

/// Result of a client list request: the clients, or a user-facing error.
typedef HotspotClientsResult = ({List<HotspotClient>? clients, String? error});

/// Hotspots of one Pi, over HTTP only.
///
/// [client] returns the dashboard's current HTTP client, or null when the
/// Pi is managed over BLE (no hotspot management then). Call [sync]
/// whenever that may have changed; it loads when a (new) client appears.
///
/// While any hotspot is `starting`, [load] repeats every [pollInterval],
/// for at most [pollTimeout] per series. Every action and every [load]
/// (reload, retry) starts a new series; poll ticks don't.
/// Nothing runs or notifies after [dispose].
class HotspotController extends ChangeNotifier {
  HotspotController({
    required PiApiClient? Function() client,
    required this._refreshToken,
    this.pollInterval = const Duration(seconds: 2),
    this.pollTimeout = const Duration(seconds: 60),
  }) : _clientOf = client;

  final PiApiClient? Function() _clientOf;
  final Future<bool> Function() _refreshToken;
  final Duration pollInterval;
  final Duration pollTimeout;

  HotspotList? _list;
  bool _loading = false;
  String? _error;
  bool _unsupported = false;
  final Set<String> _busy = {};
  PiApiClient? _lastClient;
  Timer? _pollTimer;
  DateTime? _pollDeadline;
  int _generation = 0;
  bool _disposed = false;

  /// Whether hotspots can be managed now (HTTP client present).
  bool get available => _clientOf() != null;

  /// Latest list, or null before the first successful load.
  HotspotList? get list => _list;

  /// True while a [load] runs.
  bool get loading => _loading;

  /// Why the last [load] failed, or null.
  String? get error => _error;

  /// The Pi's software has no hotspot API (404 on `GET /hotspot`).
  bool get unsupported => _unsupported;

  /// Whether nftables is installed on the Pi; false before the first load.
  bool get firewallAvailable => _list?.firewallAvailable ?? false;

  /// The hotspot configured on [iface], or null.
  Hotspot? hotspotOf(String iface) => _list?.of(iface);

  /// Whether the hotspot on [iface] is enabled (on, starting or failed).
  /// While it is, the interface can't be used again, connected or freed.
  bool isEnabled(String iface) => hotspotOf(iface)?.enabled ?? false;

  /// Whether an action runs on [iface].
  bool isBusy(String iface) => _busy.contains(iface);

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
      _unsupported = false;
      _loading = false;
      _notify();
      return;
    }
    unawaited(load());
  }

  /// `GET /hotspot`. Errors end up in [error]; the last list stays shown.
  ///
  /// For callers outside the poll timer (reload, retry, new client, after an
  /// action): starts a new polling series.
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
      final list = await _call((c) => c.listHotspots());
      if (_stale(generation)) return;
      _list = list;
      _error = null;
      _unsupported = false;
    } on PiApiException catch (e) {
      if (_stale(generation)) return;
      debugPrint('Hotspot: list failed (${e.kind.name})');
      _unsupported = e.kind == PiApiErrorKind.notFound;
      _error = _unsupported
          ? "This Pi's software doesn't support hotspots. Update it."
          : hotspotErrorText(e);
    }
    _loading = false;
    _schedulePoll();
    _notify();
  }

  /// Turns the hotspot on [iface] on or off. Returns a user-facing error,
  /// or null.
  Future<String?> setEnabled(String iface, {required bool enabled}) =>
      enabled ? enable(iface) : disable(iface);

  /// Turns the hotspot on [iface] on (kept on across reboots).
  Future<String?> enable(String iface) =>
      _action(iface, (c) => c.enableHotspot(iface), 'enable');

  /// Turns the hotspot on [iface] off (config kept).
  Future<String?> disable(String iface) =>
      _action(iface, (c) => c.disableHotspot(iface), 'disable');

  /// Creates or replaces the hotspot config of [iface].
  Future<String?> configure(String iface, HotspotSettings settings) =>
      _action(iface, (c) => c.configureHotspot(iface, settings), 'configure');

  /// Turns the hotspot on [iface] off and removes its config.
  Future<String?> delete(String iface) => _action(iface, (c) async {
    await c.deleteHotspot(iface);
    _remove(iface);
    return null;
  }, 'delete');

  /// `GET /hotspot/{iface}/clients`.
  Future<HotspotClientsResult> clients(String iface) =>
      _clientsCall((c) => c.hotspotClients(iface), 'clients');

  /// Blocks or unblocks [mac] on [iface]. Returns the updated list.
  Future<HotspotClientsResult> setBlocked(
    String iface,
    String mac, {
    required bool blocked,
  }) => _clientsCall(
    (c) => c.setHotspotClientBlocked(iface, mac, blocked: blocked),
    blocked ? 'block' : 'unblock',
  );

  Future<HotspotClientsResult> _clientsCall(
    Future<List<HotspotClient>> Function(PiApiClient c) op,
    String what,
  ) async {
    if (_disposed) return (clients: null, error: null);
    if (_clientOf() == null) return (clients: null, error: _noHttpText);
    try {
      return (clients: await _call(op), error: null);
    } on PiApiException catch (e) {
      debugPrint('Hotspot: $what failed (${e.kind.name})');
      return (clients: null, error: hotspotErrorText(e));
    }
  }

  Future<String?> _action(
    String iface,
    Future<Hotspot?> Function(PiApiClient c) op,
    String what,
  ) async {
    if (_disposed || _busy.contains(iface)) return null;
    if (_clientOf() == null) return _noHttpText;
    // Drops in-flight loads: they may predate this action.
    _generation++;
    _busy.add(iface);
    _notify();
    String? error;
    try {
      final hotspot = await _call(op);
      if (hotspot != null) _replace(hotspot);
    } on PiApiException catch (e) {
      debugPrint('Hotspot: $what failed (${e.kind.name})');
      error = hotspotErrorText(e);
    } finally {
      _busy.remove(iface);
    }
    if (_disposed) return error;
    // A new polling series for the result.
    await load();
    return error;
  }

  void _replace(Hotspot hotspot) {
    final list = _list;
    if (list == null) return;
    final found = list.hotspots.any((h) => h.interface == hotspot.interface);
    _list = HotspotList(
      firewallAvailable: list.firewallAvailable,
      hotspots: List.unmodifiable([
        for (final h in list.hotspots)
          h.interface == hotspot.interface ? hotspot : h,
        if (!found) hotspot,
      ]),
    );
  }

  void _remove(String iface) {
    final list = _list;
    if (list == null) return;
    _list = HotspotList(
      firewallAvailable: list.firewallAvailable,
      hotspots: List.unmodifiable(
        list.hotspots.where((h) => h.interface != iface),
      ),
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
    final starting = _list?.hotspots.any((h) => h.isStarting) ?? false;
    if (!starting || _clientOf() == null) {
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
    "The hotspot is managed over the Pi's network. Put this phone on its "
    'network.';

/// Short user-facing text for a failed hotspot request. Uses the server's
/// own message where it explains the problem (invalid field, conflict);
/// those never contain the password.
String hotspotErrorText(PiApiException e) {
  if (isResetInProgress(e)) return resetInProgressText;
  final lower = e.message.toLowerCase();
  return switch (e.kind) {
    PiApiErrorKind.unauthorized =>
      "The Pi rejected the app's API token. Reload and retry.",
    // 409s: the client maps every one that isn't the free rule to busy;
    // the server's `conflict:` prefix tells a real conflict apart.
    PiApiErrorKind.busy || PiApiErrorKind.conflict =>
      lower.contains('interface is not free')
          ? 'Free this interface first.'
          : lower.contains('hotspot is on')
          ? 'Turn off the hotspot first.'
          : lower.startsWith('conflict:')
          ? _serverDetail(e.message)
          : 'Another change to this interface is running. Wait and retry.',
    PiApiErrorKind.notFound =>
      'This interface or its hotspot is gone from the Pi. Reload.',
    PiApiErrorKind.invalid => _serverDetail(e.message),
    PiApiErrorKind.unavailable =>
      "nftables or NetworkManager isn't available on the Pi. Install "
          'nftables (sudo apt install nftables) and retry.',
    PiApiErrorKind.unreachable =>
      "Can't reach the Pi. Check this phone's network and retry.",
    PiApiErrorKind.protocol => 'The Pi sent an unexpected answer. Retry.',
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
