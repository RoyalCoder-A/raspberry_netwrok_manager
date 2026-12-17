import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../models/hotspot.dart';
import '../models/network.dart';
import '../models/reset.dart';
import '../models/route.dart';
import '../models/vpn.dart';

enum PiApiErrorKind {
  /// 401: missing or wrong API token.
  unauthorized,

  /// 409: a connect is already running on that interface.
  busy,

  /// 409 on free: no other Wi-Fi/Ethernet interface is connected, so the
  /// interface can't be freed. Told apart from [busy] by the server's error
  /// message (see [HttpPiApiClient]).
  conflict,

  /// 404: unknown interface (or not Wi-Fi).
  notFound,

  /// 400: invalid request (SSID, password, ...).
  invalid,

  /// 503: NetworkManager isn't available on the Pi.
  unavailable,

  /// Timeout, socket or connection error: the Pi can't be reached.
  unreachable,

  /// Unexpected status code or malformed response.
  protocol,
}

/// Typed error of [PiApiClient]. [message] never contains secrets.
class PiApiException implements Exception {
  const PiApiException(this.kind, this.message, {this.statusCode});

  final PiApiErrorKind kind;
  final String message;
  final int? statusCode;

  @override
  String toString() =>
      'PiApiException(${kind.name}'
      '${statusCode == null ? '' : ', $statusCode'}): $message';
}

/// The Pi's HTTP API (`/api/v1`). Every method throws [PiApiException].
abstract class PiApiClient {
  /// `GET /health` (no auth).
  Future<ServiceHealth> health();

  /// `GET /network`.
  Future<NetworkStatus> network();

  /// `GET /wifi/{iface}/networks`.
  Future<List<WifiNetwork>> scan(String iface);

  /// `POST /wifi/{iface}/connect`. Returns the `connecting` operation; poll
  /// [network] for the result. An empty [password] is sent as `null` (open
  /// network).
  Future<WifiOperation> connect(String iface, String ssid, String? password);

  /// `POST /wifi/{iface}/free`: disconnects [iface] and keeps it disconnected
  /// (reserved for later use). Returns the updated interface. Idempotent.
  ///
  /// Throws [PiApiErrorKind.conflict] when no other interface is connected,
  /// [PiApiErrorKind.busy] while a connect is running on [iface],
  /// [PiApiErrorKind.notFound] for an unknown or non-Wi-Fi interface.
  Future<NetInterface> free(String iface);

  /// `POST /wifi/{iface}/unfree`: lets [iface] autoconnect again. Returns the
  /// updated interface. Idempotent.
  Future<NetInterface> unfree(String iface);

  /// `GET /vpn`: every stored OpenVPN config with its live state.
  Future<VpnList> listVpn();

  /// `POST /vpn`: uploads a config. Returns it with the directives the Pi
  /// dropped. Throws [PiApiErrorKind.invalid] for a rejected config and a
  /// 409 kind for too many configs or a duplicate name.
  Future<VpnCreated> createVpn(VpnCreate request);

  /// `PATCH /vpn/{id}`: renames or changes credentials / proxy.
  Future<VpnConfig> updateVpn(int id, VpnUpdate update);

  /// `POST /vpn/{id}/connect` (202): keeps the tunnel up.
  Future<VpnConfig> connectVpn(int id);

  /// `POST /vpn/{id}/disconnect`: keeps the tunnel down.
  Future<VpnConfig> disconnectVpn(int id);

  /// `DELETE /vpn/{id}` (204, no body).
  Future<void> deleteVpn(int id);

  /// `GET /hotspot`: the configured hotspots and whether nftables is there.
  Future<HotspotList> listHotspots();

  /// `PUT /hotspot/{iface}`: creates or replaces the hotspot config of
  /// [iface]. Throws [PiApiErrorKind.invalid] for a rejected field,
  /// [PiApiErrorKind.notFound] when [iface] isn't Wi-Fi.
  Future<Hotspot> configureHotspot(String iface, HotspotSettings settings);

  /// `POST /hotspot/{iface}/enable` (202, usually `starting`). A 409 is
  /// busy, or `conflict: interface is not free`; 503 means nftables or
  /// NetworkManager is missing.
  Future<Hotspot> enableHotspot(String iface);

  /// `POST /hotspot/{iface}/disable`. Idempotent.
  Future<Hotspot> disableHotspot(String iface);

  /// `DELETE /hotspot/{iface}` (204, no body): turns it off and removes the
  /// config.
  Future<void> deleteHotspot(String iface);

  /// `GET /hotspot/{iface}/clients`.
  Future<List<HotspotClient>> hotspotClients(String iface);

  /// `POST /hotspot/{iface}/clients/{mac}/block` or `/unblock`. Returns the
  /// updated client list. A 409 is busy or the 64 blocked MACs limit.
  Future<List<HotspotClient>> setHotspotClientBlocked(
    String iface,
    String mac, {
    required bool blocked,
  });

  /// `GET /routes`: the ordered routes with their live status and whether
  /// the routing tools are installed.
  Future<PolicyRouteList> listRoutes();

  /// `POST /routes` (201): appends a route. Throws
  /// [PiApiErrorKind.invalid] for a rejected field and a 409 kind for a
  /// duplicate name or too many routes.
  Future<PolicyRoute> createRoute(RouteRequest request);

  /// `PUT /routes/{id}`: replaces a route, keeping its position.
  Future<PolicyRoute> updateRoute(int id, RouteRequest request);

  /// `DELETE /routes/{id}` (204, no body).
  Future<void> deleteRoute(int id);

  /// `POST /routes/{id}/enable` or `/disable`.
  Future<PolicyRoute> setRouteEnabled(int id, {required bool enabled});

  /// `PUT /routes/order` with `{"ids": [...]}`, a permutation of all ids.
  /// Returns the routes in their new order.
  Future<List<PolicyRoute>> reorderRoutes(List<int> ids);

  /// `POST /reset` (202): starts a reset of the checked categories in the
  /// background. Poll [getReset] for progress and the report. Throws
  /// [PiApiErrorKind.invalid] for an invalid selection and a 409 kind (see
  /// [isResetInProgress]) when a reset already runs.
  Future<ResetState> startReset(ResetRequest request);

  /// `GET /reset`: the running or last reset.
  Future<ResetState> getReset();

  /// Releases the underlying HTTP client.
  void close();
}

/// Whether [e] is the server's 409 `conflict: reset in progress`: while a
/// reset runs, the Pi refuses every other change.
bool isResetInProgress(PiApiException e) =>
    (e.kind == PiApiErrorKind.busy || e.kind == PiApiErrorKind.conflict) &&
    e.message.toLowerCase().contains('reset in progress');

/// User-facing text for [isResetInProgress].
const String resetInProgressText =
    'A reset is running on this Pi. Wait for it to finish, then retry.';

/// [PiApiClient] over plain HTTP on the LAN with a Bearer token.
class HttpPiApiClient implements PiApiClient {
  HttpPiApiClient({
    required this.host,
    required this.port,
    required this._token,
    this.timeout = const Duration(seconds: 5),
    this.scanTimeout = const Duration(seconds: 15),
    this.vpnActionTimeout = const Duration(seconds: 15),
    this.vpnUploadTimeout = const Duration(seconds: 30),
    this.hotspotActionTimeout = const Duration(seconds: 35),
    this.routeActionTimeout = const Duration(seconds: 35),
  });

  final String host;
  final int port;

  /// Timeout for [health], [network], [connect], [free] and [unfree].
  final Duration timeout;

  /// Timeout for [scan]: the Pi waits for a fresh Wi-Fi scan (up to ~5 s on
  /// the server, longer on slow dongles) before answering.
  final Duration scanTimeout;

  /// Timeout for [updateVpn], [connectVpn], [disconnectVpn] and [deleteVpn]:
  /// the Pi starts, stops or restarts a systemd unit before answering.
  final Duration vpnActionTimeout;

  /// Timeout for [createVpn] (up to 512 KiB body, sanitizing, disk writes).
  final Duration vpnUploadTimeout;

  /// Timeout for hotspot changes (configure, enable, disable, delete,
  /// block, unblock): the Pi applies a NetworkManager profile and loads the
  /// firewall through a systemd unit before answering (worst case ~20 s:
  /// deactivation wait plus the firewall job). Longer than the server's own
  /// 30 s request timeout, so the Pi always answers first.
  final Duration hotspotActionTimeout;

  /// Timeout for route changes (create, update, delete, enable, disable,
  /// reorder): the Pi saves the change and reconciles the rules through
  /// systemd units (sysctl, nft, ip) before answering. Longer than the
  /// server's own 30 s request timeout, so the Pi always answers first.
  final Duration routeActionTimeout;
  final String _token;
  final http.Client _client = http.Client();

  Uri _uri(List<String> segments) => Uri(
    scheme: 'http',
    host: host,
    port: port,
    // Uri percent-encodes each segment, including '/'.
    pathSegments: ['api', 'v1', ...segments],
  );

  Map<String, String> get _authHeaders => {
    'Authorization': 'Bearer $_token',
    'Accept': 'application/json',
  };

  @override
  Future<ServiceHealth> health() => _send(
    () => _client.get(
      _uri(['health']),
      headers: const {'Accept': 'application/json'},
    ),
    ServiceHealth.fromJson,
  );

  @override
  Future<NetworkStatus> network() => _send(
    () => _client.get(_uri(['network']), headers: _authHeaders),
    NetworkStatus.fromJson,
  );

  @override
  Future<List<WifiNetwork>> scan(String iface) => _send(
    () => _client.get(_uri(['wifi', iface, 'networks']), headers: _authHeaders),
    WifiNetwork.listFromJson,
    timeout: scanTimeout,
  );

  @override
  Future<WifiOperation> connect(String iface, String ssid, String? password) =>
      _send(
        () => _client.post(
          _uri(['wifi', iface, 'connect']),
          headers: {..._authHeaders, 'Content-Type': 'application/json'},
          body: jsonEncode({
            'ssid': ssid,
            'password': (password == null || password.isEmpty)
                ? null
                : password,
          }),
        ),
        (json) {
          if (json is! Map) {
            throw FormatException('connect response must be an object', json);
          }
          return WifiOperation.fromJson(json['operation']);
        },
      );

  @override
  Future<NetInterface> free(String iface) => _postEmpty(iface, 'free');

  @override
  Future<NetInterface> unfree(String iface) => _postEmpty(iface, 'unfree');

  Future<NetInterface> _postEmpty(String iface, String action) => _send(
    () => _client.post(
      _uri(['wifi', iface, action]),
      headers: {..._authHeaders, 'Content-Type': 'application/json'},
      body: '{}',
    ),
    NetInterface.fromWrappedJson,
  );

  Map<String, String> get _jsonHeaders => {
    ..._authHeaders,
    'Content-Type': 'application/json',
  };

  @override
  Future<VpnList> listVpn() => _send(
    () => _client.get(_uri(['vpn']), headers: _authHeaders),
    VpnList.fromJson,
  );

  @override
  Future<VpnCreated> createVpn(VpnCreate request) => _send(
    () => _client.post(
      _uri(['vpn']),
      headers: _jsonHeaders,
      body: jsonEncode(request.toJson()),
    ),
    VpnCreated.fromJson,
    timeout: vpnUploadTimeout,
  );

  @override
  Future<VpnConfig> updateVpn(int id, VpnUpdate update) => _send(
    () => _client.patch(
      _uri(['vpn', '$id']),
      headers: _jsonHeaders,
      body: jsonEncode(update.toJson()),
    ),
    VpnConfig.fromWrappedJson,
    timeout: vpnActionTimeout,
  );

  @override
  Future<VpnConfig> connectVpn(int id) => _vpnAction(id, 'connect');

  @override
  Future<VpnConfig> disconnectVpn(int id) => _vpnAction(id, 'disconnect');

  Future<VpnConfig> _vpnAction(int id, String action) => _send(
    () => _client.post(
      _uri(['vpn', '$id', action]),
      headers: _jsonHeaders,
      body: '{}',
    ),
    VpnConfig.fromWrappedJson,
    timeout: vpnActionTimeout,
  );

  @override
  Future<void> deleteVpn(int id) => _send(
    () => _client.delete(_uri(['vpn', '$id']), headers: _authHeaders),
    (_) {},
    timeout: vpnActionTimeout,
  );

  @override
  Future<HotspotList> listHotspots() => _send(
    () => _client.get(_uri(['hotspot']), headers: _authHeaders),
    HotspotList.fromJson,
  );

  @override
  Future<Hotspot> configureHotspot(String iface, HotspotSettings settings) =>
      _send(
        () => _client.put(
          _uri(['hotspot', iface]),
          headers: _jsonHeaders,
          body: jsonEncode(settings.toJson()),
        ),
        Hotspot.fromWrappedJson,
        timeout: hotspotActionTimeout,
      );

  @override
  Future<Hotspot> enableHotspot(String iface) =>
      _hotspotAction(iface, 'enable');

  @override
  Future<Hotspot> disableHotspot(String iface) =>
      _hotspotAction(iface, 'disable');

  Future<Hotspot> _hotspotAction(String iface, String action) => _send(
    () => _client.post(
      _uri(['hotspot', iface, action]),
      headers: _jsonHeaders,
      body: '{}',
    ),
    Hotspot.fromWrappedJson,
    timeout: hotspotActionTimeout,
  );

  @override
  Future<void> deleteHotspot(String iface) => _send(
    () => _client.delete(_uri(['hotspot', iface]), headers: _authHeaders),
    (_) {},
    timeout: hotspotActionTimeout,
  );

  @override
  Future<List<HotspotClient>> hotspotClients(String iface) => _send(
    () =>
        _client.get(_uri(['hotspot', iface, 'clients']), headers: _authHeaders),
    HotspotClient.listFromJson,
  );

  @override
  Future<List<HotspotClient>> setHotspotClientBlocked(
    String iface,
    String mac, {
    required bool blocked,
  }) => _send(
    () => _client.post(
      _uri(['hotspot', iface, 'clients', mac, blocked ? 'block' : 'unblock']),
      headers: _jsonHeaders,
      body: '{}',
    ),
    HotspotClient.listFromJson,
    timeout: hotspotActionTimeout,
  );

  @override
  Future<PolicyRouteList> listRoutes() => _send(
    () => _client.get(_uri(['routes']), headers: _authHeaders),
    PolicyRouteList.fromJson,
  );

  @override
  Future<PolicyRoute> createRoute(RouteRequest request) => _send(
    () => _client.post(
      _uri(['routes']),
      headers: _jsonHeaders,
      body: jsonEncode(request.toJson()),
    ),
    PolicyRoute.fromWrappedJson,
    timeout: routeActionTimeout,
  );

  @override
  Future<PolicyRoute> updateRoute(int id, RouteRequest request) => _send(
    () => _client.put(
      _uri(['routes', '$id']),
      headers: _jsonHeaders,
      body: jsonEncode(request.toJson()),
    ),
    PolicyRoute.fromWrappedJson,
    timeout: routeActionTimeout,
  );

  @override
  Future<void> deleteRoute(int id) => _send(
    () => _client.delete(_uri(['routes', '$id']), headers: _authHeaders),
    (_) {},
    timeout: routeActionTimeout,
  );

  @override
  Future<PolicyRoute> setRouteEnabled(int id, {required bool enabled}) => _send(
    () => _client.post(
      _uri(['routes', '$id', enabled ? 'enable' : 'disable']),
      headers: _jsonHeaders,
      body: '{}',
    ),
    PolicyRoute.fromWrappedJson,
    timeout: routeActionTimeout,
  );

  @override
  Future<List<PolicyRoute>> reorderRoutes(List<int> ids) => _send(
    () => _client.put(
      _uri(['routes', 'order']),
      headers: _jsonHeaders,
      body: jsonEncode({'ids': ids}),
    ),
    PolicyRoute.listFromJson,
    timeout: routeActionTimeout,
  );

  @override
  Future<ResetState> startReset(ResetRequest request) => _send(
    () => _client.post(
      _uri(['reset']),
      headers: _jsonHeaders,
      body: jsonEncode(request.toJson()),
    ),
    ResetState.fromWrappedJson,
  );

  @override
  Future<ResetState> getReset() => _send(
    () => _client.get(_uri(['reset']), headers: _authHeaders),
    ResetState.fromWrappedJson,
  );

  @override
  void close() {
    _client.close();
  }

  Future<T> _send<T>(
    Future<http.Response> Function() request,
    T Function(Object? json) parse, {
    Duration? timeout,
  }) async {
    final http.Response res;
    try {
      res = await request().timeout(timeout ?? this.timeout);
    } on TimeoutException {
      throw const PiApiException(PiApiErrorKind.unreachable, 'timed out');
    } on SocketException catch (e) {
      throw PiApiException(PiApiErrorKind.unreachable, e.message);
    } on http.ClientException catch (e) {
      throw PiApiException(PiApiErrorKind.unreachable, e.message);
    }

    final code = res.statusCode;
    if (code < 200 || code >= 300) {
      final message = _errorMessage(res);
      final kind = switch (code) {
        400 => PiApiErrorKind.invalid,
        401 => PiApiErrorKind.unauthorized,
        404 => PiApiErrorKind.notFound,
        409 => _conflictKind(message),
        503 => PiApiErrorKind.unavailable,
        _ => PiApiErrorKind.protocol,
      };
      throw PiApiException(kind, message, statusCode: code);
    }

    try {
      // 204 (DELETE) has no body: parse gets null and decides.
      final body = res.bodyBytes;
      return parse(
        code == 204 || body.isEmpty ? null : jsonDecode(utf8.decode(body)),
      );
    } on FormatException catch (e) {
      debugPrint('PiApiClient: malformed response: ${e.message}');
      throw PiApiException(
        PiApiErrorKind.protocol,
        'malformed response: ${e.message}',
        statusCode: code,
      );
    }
  }

  /// Tells the two kinds of 409 apart. The server uses 409 both for a busy
  /// interface (`Error::Busy`, "... busy" / "... in progress") and for the
  /// free safety rule (`Error::Conflict`, "no other connected interface")
  /// and the hotspot rule (`Error::Conflict`, "hotspot is on": a hotspot
  /// keeps its interface free, so connect / free / unfree are refused),
  /// with only the `{"error"}` text differing. Heuristic: a message that
  /// mentions either rule is a conflict; everything else (including unknown
  /// wording) stays [PiApiErrorKind.busy], the historical meaning of 409.
  static PiApiErrorKind _conflictKind(String message) {
    final m = message.toLowerCase();
    return m.contains('no other connected interface') ||
            m.contains('hotspot is on')
        ? PiApiErrorKind.conflict
        : PiApiErrorKind.busy;
  }

  /// The server's `{"error": "..."}` message, or the reason phrase.
  static String _errorMessage(http.Response res) {
    try {
      final json = jsonDecode(utf8.decode(res.bodyBytes));
      if (json is Map) {
        final error = json['error'];
        if (error is String && error.isNotEmpty) return error;
      }
    } on FormatException {
      // Fall through.
    }
    return res.reasonPhrase ?? 'HTTP ${res.statusCode}';
  }
}
