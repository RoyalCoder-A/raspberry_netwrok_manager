import '../../api/pi_api_client.dart';
import '../../ble/pi_link.dart';
import '../../models/network.dart';

/// Why a [WifiTransport] call failed.
enum WifiTransportErrorKind {
  /// A connect is already running on that interface.
  busy,

  /// The request breaks a rule on the Pi: free with no other Wi-Fi/Ethernet
  /// interface connected, or connect / free / unfree while a hotspot runs
  /// on the interface (`hotspot is on`; only HTTP carries that message).
  conflict,

  /// The Pi can't be reached over this transport (HTTP timeout or socket
  /// error, BLE link dropped or timed out).
  unreachable,

  /// Unknown interface, or not Wi-Fi.
  notFound,

  /// The Pi rejected the request (SSID or password).
  invalid,

  /// NetworkManager isn't available on the Pi.
  unavailable,

  /// The API token or the BLE authorization was rejected, even after one
  /// refresh.
  unauthorized,

  /// Anything else.
  failed,
}

/// Typed error of [WifiTransport]. [message] never contains secrets.
class WifiTransportException implements Exception {
  const WifiTransportException(
    this.kind,
    this.message, {
    this.resetInProgress = false,
  });

  final WifiTransportErrorKind kind;
  final String message;

  /// The Pi refused the request because a reset runs on it (HTTP 409
  /// `reset in progress`, see `isResetInProgress`). Always false over BLE.
  final bool resetInProgress;

  @override
  String toString() => 'WifiTransportException(${kind.name}): $message';
}

/// Wi-Fi management of one Pi, over HTTP or BLE. Every method throws
/// [WifiTransportException].
abstract class WifiTransport {
  /// Networks seen by [iface].
  Future<List<WifiNetwork>> scan(String iface);

  /// Starts switching [iface] to [ssid]. [password] null means an open
  /// network. Returns the `connecting` operation.
  Future<WifiOperation> connect(String iface, String ssid, String? password);

  /// The current state of [iface], or null if the Pi doesn't report it.
  Future<NetInterface?> status(String iface);

  /// Frees [iface]: disconnects it and blocks autoconnect. Returns its new
  /// state. Throws [WifiTransportErrorKind.conflict] when no other interface
  /// is connected.
  Future<NetInterface> free(String iface);

  /// Makes a freed [iface] usable again (autoconnect back on). Returns its
  /// new state.
  Future<NetInterface> unfree(String iface);
}

/// [WifiTransport] over the Pi's HTTP API.
///
/// [client] returns the current client (it changes when the token or IP
/// does). On a 401, [onUnauthorized] refreshes the token once; when it
/// returns true the call is retried with the new client.
class HttpWifiTransport implements WifiTransport {
  HttpWifiTransport(this._client, {this.onUnauthorized});

  final PiApiClient Function() _client;
  final Future<bool> Function()? onUnauthorized;

  @override
  Future<List<WifiNetwork>> scan(String iface) => _run((c) => c.scan(iface));

  @override
  Future<WifiOperation> connect(String iface, String ssid, String? password) =>
      _run((c) => c.connect(iface, ssid, password));

  @override
  Future<NetInterface?> status(String iface) =>
      _run((c) async => (await c.network()).interface(iface));

  @override
  Future<NetInterface> free(String iface) => _run((c) => c.free(iface));

  @override
  Future<NetInterface> unfree(String iface) => _run((c) => c.unfree(iface));

  Future<T> _run<T>(Future<T> Function(PiApiClient c) op) async {
    try {
      try {
        return await op(_client());
      } on PiApiException catch (e) {
        final refresh = onUnauthorized;
        if (e.kind != PiApiErrorKind.unauthorized || refresh == null) rethrow;
        if (!await refresh()) rethrow;
        return await op(_client());
      }
    } on PiApiException catch (e) {
      throw WifiTransportException(
        _kindOf(e.kind),
        e.message,
        resetInProgress: isResetInProgress(e),
      );
    }
  }

  static WifiTransportErrorKind _kindOf(PiApiErrorKind kind) => switch (kind) {
    PiApiErrorKind.unauthorized => WifiTransportErrorKind.unauthorized,
    PiApiErrorKind.busy => WifiTransportErrorKind.busy,
    PiApiErrorKind.conflict => WifiTransportErrorKind.conflict,
    PiApiErrorKind.notFound => WifiTransportErrorKind.notFound,
    PiApiErrorKind.invalid => WifiTransportErrorKind.invalid,
    PiApiErrorKind.unavailable => WifiTransportErrorKind.unavailable,
    PiApiErrorKind.unreachable => WifiTransportErrorKind.unreachable,
    PiApiErrorKind.protocol => WifiTransportErrorKind.failed,
  };
}

/// [WifiTransport] over the BLE link.
///
/// When the Pi reports the link as unauthorized (the 30 min authorization
/// expired), [reauthenticate] writes the PIN again and the call is retried
/// once.
class BleWifiTransport implements WifiTransport {
  BleWifiTransport(this._link, {this.reauthenticate});

  final PiLink _link;
  final Future<void> Function()? reauthenticate;

  @override
  Future<List<WifiNetwork>> scan(String iface) =>
      _run(() => _link.wifiScan(iface));

  @override
  Future<WifiOperation> connect(String iface, String ssid, String? password) =>
      _run(() => _link.wifiConnect(iface, ssid, password));

  @override
  Future<NetInterface?> status(String iface) => _run(() async {
    for (final i in await _link.wifiStatus()) {
      if (i.name == iface) return i;
    }
    return null;
  });

  @override
  Future<NetInterface> free(String iface) => _run(() => _link.wifiFree(iface));

  @override
  Future<NetInterface> unfree(String iface) =>
      _run(() => _link.wifiUnfree(iface));

  Future<T> _run<T>(Future<T> Function() op) async {
    try {
      try {
        return await op();
      } on PiLinkError catch (e) {
        final reauth = reauthenticate;
        if (!_isUnauthorized(e) || reauth == null) rethrow;
        await reauth();
        return await op();
      }
    } on PiLinkError catch (e) {
      throw WifiTransportException(_kindOf(e), e.message);
    } on PiAuthRejected {
      throw const WifiTransportException(
        WifiTransportErrorKind.unauthorized,
        'PIN rejected.',
      );
    }
  }

  static bool _isUnauthorized(PiLinkError e) =>
      e.kind == PiLinkErrorKind.unauthorized ||
      (e.kind == PiLinkErrorKind.remote &&
          e.remoteCode == PiRemoteError.unauthorized);

  static WifiTransportErrorKind _kindOf(PiLinkError e) {
    if (_isUnauthorized(e)) return WifiTransportErrorKind.unauthorized;
    return switch (e.kind) {
      PiLinkErrorKind.remote => switch (e.remoteCode) {
        PiRemoteError.busy => WifiTransportErrorKind.busy,
        PiRemoteError.conflict => WifiTransportErrorKind.conflict,
        PiRemoteError.notFound => WifiTransportErrorKind.notFound,
        PiRemoteError.invalidInput => WifiTransportErrorKind.invalid,
        PiRemoteError.unavailable => WifiTransportErrorKind.unavailable,
        _ => WifiTransportErrorKind.failed,
      },
      PiLinkErrorKind.disconnected ||
      PiLinkErrorKind.timeout ||
      PiLinkErrorKind.bluetoothOff => WifiTransportErrorKind.unreachable,
      _ => WifiTransportErrorKind.failed,
    };
  }
}
