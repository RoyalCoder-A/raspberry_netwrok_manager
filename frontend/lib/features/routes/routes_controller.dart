import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../api/pi_api_client.dart';
import '../../models/route.dart';

/// Result of [RoutesController.create] / [RoutesController.update]: the
/// saved route, or a user-facing error.
typedef RouteSaveResult = ({PolicyRoute? route, String? error});

/// Policy routes of one Pi, over HTTP only.
///
/// [client] returns the dashboard's current HTTP client, or null when the
/// Pi is managed over BLE (no route management then). Call [sync] whenever
/// that may have changed; it loads when a (new) client appears.
///
/// While any enabled route is `waiting`, [load] repeats every
/// [pollInterval], for at most [pollTimeout] per series. Every action and
/// every [load] (reload, retry) starts a new series; poll ticks don't.
/// Nothing runs or notifies after [dispose].
class RoutesController extends ChangeNotifier {
  RoutesController({
    required PiApiClient? Function() client,
    required this._refreshToken,
    this.pollInterval = const Duration(seconds: 5),
    this.pollTimeout = const Duration(seconds: 60),
  }) : _clientOf = client;

  final PiApiClient? Function() _clientOf;
  final Future<bool> Function() _refreshToken;
  final Duration pollInterval;
  final Duration pollTimeout;

  PolicyRouteList? _list;
  bool _loading = false;
  String? _error;
  final Set<int> _busy = {};
  bool _creating = false;
  bool _reordering = false;
  PiApiClient? _lastClient;
  Timer? _pollTimer;
  DateTime? _pollDeadline;
  int _generation = 0;
  bool _disposed = false;

  /// Whether routes can be managed now (HTTP client present).
  bool get available => _clientOf() != null;

  /// Latest list, or null before the first successful load.
  PolicyRouteList? get list => _list;

  /// In order: the first matching route wins.
  List<PolicyRoute> get routes => _list?.routes ?? const [];

  /// Whether `ip`, `nft` and `sysctl` are installed on the Pi; true before
  /// the first load (no warning until the Pi says so).
  bool get toolsAvailable => _list?.available ?? true;

  /// True while a [load] runs.
  bool get loading => _loading;

  /// Why the last [load] failed, or null.
  String? get error => _error;

  /// Whether an action runs on route [id].
  bool isBusy(int id) => _busy.contains(id);

  /// True while a reorder request runs.
  bool get reordering => _reordering;

  bool get canAdd => _list != null && routes.length < maxRoutes && !_creating;

  /// Drag-to-reorder is allowed: no other change to the routes is running.
  bool get canReorder =>
      _list != null && !_reordering && _busy.isEmpty && routes.length > 1;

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

  /// `GET /routes`. Errors end up in [error]; the last list stays shown.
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
      final list = await _call((c) => c.listRoutes());
      if (_stale(generation)) return;
      _list = list;
      _error = null;
    } on PiApiException catch (e) {
      if (_stale(generation)) return;
      debugPrint('Routes: list failed (${e.kind.name})');
      _error = e.kind == PiApiErrorKind.notFound
          ? "This Pi's software doesn't support routes. Update it."
          : routeErrorText(e);
    }
    _loading = false;
    _schedulePoll();
    _notify();
  }

  /// Appends a new route.
  Future<RouteSaveResult> create(RouteRequest request) async {
    if (_disposed) return (route: null, error: null);
    if (_clientOf() == null) return (route: null, error: _noHttpText);
    _creating = true;
    _notify();
    RouteSaveResult result;
    try {
      final route = await _call((c) => c.createRoute(request));
      result = (route: route, error: null);
    } on PiApiException catch (e) {
      debugPrint('Routes: create failed (${e.kind.name})');
      result = (route: null, error: routeErrorText(e));
    } finally {
      _creating = false;
    }
    if (_disposed) return result;
    await load();
    return result;
  }

  /// Replaces route [id] (keeps its position).
  Future<RouteSaveResult> update(int id, RouteRequest request) async {
    PolicyRoute? saved;
    final error = await _action(id, (c) async {
      return saved = await c.updateRoute(id, request);
    }, 'update');
    return (route: error == null ? saved : null, error: error);
  }

  /// Deletes route [id].
  Future<String?> delete(int id) => _action(id, (c) async {
    await c.deleteRoute(id);
    _remove(id);
    return null;
  }, 'delete');

  /// Switches route [id] on or off.
  Future<String?> setEnabled(int id, {required bool enabled}) => _action(
    id,
    (c) => c.setRouteEnabled(id, enabled: enabled),
    enabled ? 'enable' : 'disable',
  );

  /// Moves the route at [oldIndex] to [newIndex] (both indexes in the list
  /// after removing the moved item, as `onReorderItem` gives them).
  ///
  /// Optimistic: the list shows the new order at once and goes back to the
  /// old one when the Pi refuses. Returns a user-facing error, or null.
  Future<String?> reorder(int oldIndex, int newIndex) async {
    final list = _list;
    if (_disposed || list == null || !canReorder) return null;
    if (_clientOf() == null) return _noHttpText;
    final before = list.routes;
    if (oldIndex < 0 ||
        oldIndex >= before.length ||
        newIndex < 0 ||
        newIndex >= before.length ||
        oldIndex == newIndex) {
      return null;
    }
    final moved = [...before];
    moved.insert(newIndex, moved.removeAt(oldIndex));
    // Drops in-flight loads and pending poll ticks: they predate the move.
    _generation++;
    _pollTimer?.cancel();
    _pollTimer = null;
    _reordering = true;
    _list = PolicyRouteList(
      available: list.available,
      routes: List.unmodifiable(moved),
    );
    _notify();
    String? error;
    try {
      final routes = await _call(
        (c) => c.reorderRoutes([for (final r in moved) r.id]),
      );
      if (!_disposed) {
        _list = PolicyRouteList(
          available: _list?.available ?? list.available,
          routes: routes,
        );
      }
    } on PiApiException catch (e) {
      debugPrint('Routes: reorder failed (${e.kind.name})');
      error = routeErrorText(e);
      if (!_disposed) {
        // Roll back to the order the Pi still has.
        _list = PolicyRouteList(
          available: _list?.available ?? list.available,
          routes: before,
        );
      }
    } finally {
      _reordering = false;
    }
    if (_disposed) return error;
    // A new polling series for the result (and the Pi's real order).
    await load();
    return error;
  }

  Future<String?> _action(
    int id,
    Future<PolicyRoute?> Function(PiApiClient c) op,
    String what,
  ) async {
    if (_disposed || _busy.contains(id) || _reordering) return null;
    if (_clientOf() == null) return _noHttpText;
    // Drops in-flight loads: they may predate this action.
    _generation++;
    _busy.add(id);
    _notify();
    String? error;
    try {
      final route = await _call(op);
      if (route != null) _replace(route);
    } on PiApiException catch (e) {
      debugPrint('Routes: $what failed (${e.kind.name})');
      error = routeErrorText(e);
    } finally {
      _busy.remove(id);
    }
    if (_disposed) return error;
    // A new polling series for the result.
    await load();
    return error;
  }

  void _replace(PolicyRoute route) {
    final list = _list;
    if (list == null || _disposed) return;
    _list = PolicyRouteList(
      available: list.available,
      routes: List.unmodifiable([
        for (final r in list.routes) r.id == route.id ? route : r,
      ]),
    );
  }

  void _remove(int id) {
    final list = _list;
    if (list == null || _disposed) return;
    _list = PolicyRouteList(
      available: list.available,
      routes: List.unmodifiable(list.routes.where((r) => r.id != id)),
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
    final waiting = routes.any(
      (r) => r.enabled && r.status == RouteStatus.waiting,
    );
    if (!waiting || _clientOf() == null) {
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
    "Routes are managed over the Pi's network. Put this phone on its "
    'network.';

/// Short user-facing text for a failed route request. Uses the server's own
/// message where it explains the problem (invalid field, duplicate name,
/// too many routes).
String routeErrorText(PiApiException e) => switch (e.kind) {
  _ when isResetInProgress(e) => resetInProgressText,
  PiApiErrorKind.unauthorized =>
    "The Pi rejected the app's API token. Reload and retry.",
  // 409s: the client maps every one that isn't the free rule to busy; the
  // server's `conflict:` prefix tells a real conflict apart.
  PiApiErrorKind.busy || PiApiErrorKind.conflict =>
    e.message.toLowerCase().startsWith('conflict:')
        ? _serverDetail(e.message)
        : 'Another change to the routes is running. Wait and retry.',
  PiApiErrorKind.notFound => 'This route is gone from the Pi. Reload.',
  PiApiErrorKind.invalid => _serverDetail(e.message),
  PiApiErrorKind.unavailable =>
    "The routing tools aren't available on the Pi. Install them "
        '(sudo apt install iproute2 nftables procps) and retry.',
  PiApiErrorKind.unreachable =>
    "Can't reach the Pi. Check this phone's network and retry.",
  PiApiErrorKind.protocol => 'The Pi sent an unexpected answer. Retry.',
};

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
