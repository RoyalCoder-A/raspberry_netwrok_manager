import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../models/network.dart';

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

  /// Releases the underlying HTTP client.
  void close();
}

/// [PiApiClient] over plain HTTP on the LAN with a Bearer token.
class HttpPiApiClient implements PiApiClient {
  HttpPiApiClient({
    required this.host,
    required this.port,
    required this._token,
    this.timeout = const Duration(seconds: 5),
    this.scanTimeout = const Duration(seconds: 15),
  });

  final String host;
  final int port;

  /// Timeout for [health], [network], [connect], [free] and [unfree].
  final Duration timeout;

  /// Timeout for [scan]: the Pi waits for a fresh Wi-Fi scan (up to ~5 s on
  /// the server, longer on slow dongles) before answering.
  final Duration scanTimeout;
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
      return parse(jsonDecode(utf8.decode(res.bodyBytes)));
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
  /// free safety rule (`Error::Conflict`, "no other connected interface"),
  /// with only the `{"error"}` text differing. Heuristic: a message that
  /// mentions "no other connected interface" is a conflict; everything else
  /// (including unknown wording) stays [PiApiErrorKind.busy], the historical
  /// meaning of 409.
  static PiApiErrorKind _conflictKind(String message) =>
      message.toLowerCase().contains('no other connected interface')
      ? PiApiErrorKind.conflict
      : PiApiErrorKind.busy;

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
