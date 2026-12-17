import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../api/pi_api_client.dart';
import '../../ble/pi_link.dart';
import '../../data/pi_secrets.dart';
import '../../models/network.dart';
import '../../models/pi.dart';
import '../wifi/network_picker_controller.dart'
    show isHotspotOnConflict, transportErrorText;
import '../wifi/wifi_transport.dart';

/// Creates an HTTP client for the Pi at [host]:[port] with the API [token].
typedef PiApiClientFactory = PiApiClient Function(
  String host,
  int port,
  String token,
);

/// Where the dashboard is in talking to the Pi.
enum DashboardPhase {
  /// Connecting over BLE.
  connecting,

  /// No (valid) PIN stored: waiting for [DashboardController.submitPin].
  needsPin,

  /// Writing the PIN.
  authorizing,

  /// Reading Info, the token and the network status for the first time.
  loading,

  /// The HTTP API works.
  online,

  /// The Pi has no IP; managed over BLE.
  noNetwork,

  /// The Pi has an IP but the phone can't reach it; managed over BLE.
  unreachable,

  /// BLE failed (or the API rejected the token). See
  /// [DashboardController.error]; [DashboardController.retry] starts over.
  failed,
}

/// State of the dashboard of one Pi.
///
/// Flow: BLE connect → PIN (stored one, else asked) → Info → API token
/// (stored one, else read over BLE) → `GET /network`. When the Pi has no IP
/// or can't be reached over HTTP, the network status comes from BLE instead,
/// so [status] has the same shape either way.
///
/// The BLE link stays open until [dispose]; a Changed notification reloads.
class DashboardController extends ChangeNotifier {
  DashboardController({
    required this.pi,
    required this._link,
    required this._secrets,
    required this._apiClientFactory,
  });

  final Pi pi;
  final PiLink _link;
  final PiSecrets _secrets;
  final PiApiClientFactory _apiClientFactory;

  DashboardPhase _phase = DashboardPhase.connecting;
  PiInfo? _info;
  NetworkStatus? _status;
  String? _pinError;
  String? _error;
  bool _refreshing = false;
  bool _networkManagerDown = false;
  bool _autoPickerDecided = false;
  bool _closed = false;
  String? _freeingIface;
  int _generation = 0;

  PiApiClient? _client;
  String? _clientHost;
  int? _clientPort;
  String? _clientToken;

  StreamSubscription<bool>? _stateSub;
  StreamSubscription<void>? _changedSub;

  DashboardPhase get phase => _phase;

  /// Latest BLE Info (IP, port, version).
  PiInfo? get info => _info;

  /// Latest network status, from HTTP when [phase] is online, else BLE.
  NetworkStatus? get status => _status;

  /// Why the last PIN was rejected.
  String? get pinError => _pinError;

  /// Why the dashboard [DashboardPhase.failed].
  String? get error => _error;

  /// The Pi reports that NetworkManager isn't running: no interfaces can be
  /// listed or managed.
  bool get networkManagerDown => _networkManagerDown;

  /// True while a reload runs and [status] is still shown.
  bool get refreshing => _refreshing;

  /// The interface a [free] or [unfree] (and its reload) runs on, or null.
  String? get freeingIface => _freeingIface;

  bool get _hasDataPhase =>
      _phase == DashboardPhase.online ||
      _phase == DashboardPhase.noNetwork ||
      _phase == DashboardPhase.unreachable;

  /// Connects over BLE and loads. Also used to retry after a failure.
  Future<void> start() async {
    final generation = ++_generation;
    _cancelSubs();
    _phase = DashboardPhase.connecting;
    _error = null;
    _pinError = null;
    _status = null;
    _refreshing = false;
    _notify();

    try {
      await _link.connect(pi.bleId);
    } on PiLinkError catch (e) {
      if (_stale(generation)) return;
      _fail(linkErrorText(e));
      return;
    }
    if (_stale(generation)) return;
    _stateSub = _link.connectionState.listen((up) {
      if (!up) _onLinkLost();
    });

    String? pin;
    try {
      pin = await _secrets.readPin(pi.id);
    } catch (e) {
      debugPrint('Dashboard: reading the stored PIN failed');
    }
    if (_stale(generation)) return;
    if (pin == null) {
      _phase = DashboardPhase.needsPin;
      _notify();
      return;
    }

    _phase = DashboardPhase.authorizing;
    _notify();
    try {
      await _link.authenticate(pin);
    } on PiAuthRejected {
      if (_stale(generation)) return;
      await _forgetPin();
      if (_stale(generation)) return;
      _askPin('The saved PIN was rejected. Enter the PIN.');
      return;
    } on PiLinkError catch (e) {
      if (_stale(generation)) return;
      _fail(linkErrorText(e));
      return;
    }
    if (_stale(generation)) return;
    await _afterAuth();
  }

  /// Authenticates with [pin] typed by the user and stores it only if the
  /// Pi accepts it.
  ///
  /// Returns false when the PIN was rejected (the dialog stays open and
  /// shows [pinError]); true otherwise.
  Future<bool> submitPin(String pin) async {
    if (_closed || _phase != DashboardPhase.needsPin) return true;
    final generation = _generation;
    _phase = DashboardPhase.authorizing;
    _pinError = null;
    _notify();
    try {
      await _link.authenticate(pin);
    } on PiAuthRejected {
      if (_stale(generation)) return true;
      _askPin('Wrong PIN, or too many attempts. Wait a minute and try again.');
      return false;
    } on PiLinkError catch (e) {
      if (_stale(generation)) return true;
      _fail(linkErrorText(e));
      return true;
    }
    if (_stale(generation)) return true;
    try {
      await _secrets.writePin(pi.id, pin);
    } catch (e) {
      debugPrint('Dashboard: storing the PIN failed');
    }
    if (_stale(generation)) return true;
    unawaited(_afterAuth());
    return true;
  }

  /// Reloads: re-reads Info over BLE, then the network status. Starts over
  /// when the dashboard failed.
  Future<void> refresh() async {
    if (_closed) return;
    if (_phase == DashboardPhase.failed) return start();
    if (!_hasDataPhase && _phase != DashboardPhase.loading) return;
    await _load();
  }

  /// Starts over after a failure.
  Future<void> retry() => start();

  /// Once, after the first load: the first disconnected Wi-Fi interface if
  /// no Wi-Fi interface is connected, else null. Free interfaces are ignored,
  /// so nothing opens when the only disconnected ones are free.
  String? takeAutoPickerInterface() {
    final status = _status;
    if (_autoPickerDecided ||
        !_hasDataPhase ||
        status == null ||
        _networkManagerDown) {
      return null;
    }
    _autoPickerDecided = true;
    final wifi = status.wifiInterfaces.where((i) => !i.free).toList();
    if (wifi.isEmpty || wifi.any((i) => i.isConnected)) return null;
    for (final i in wifi) {
      if (i.state == InterfaceState.disconnected) return i.name;
    }
    return null;
  }

  /// Wi-Fi management over BLE.
  WifiTransport get bleTransport =>
      BleWifiTransport(_link, reauthenticate: _reauthenticate);

  /// Wi-Fi management for the picker: HTTP when online, else BLE.
  WifiTransport get transport {
    if (_phase == DashboardPhase.online && _client != null) {
      return HttpWifiTransport(
        () =>
            _client ??
            (throw const PiApiException(
              PiApiErrorKind.unreachable,
              'No network.',
            )),
        onUnauthorized: _tryRefreshToken,
      );
    }
    return bleTransport;
  }

  /// The Pi's HTTP client while [phase] is online, else null (managed over
  /// BLE, or not loaded). The instance changes when the token or IP does,
  /// so callers read it for every request.
  PiApiClient? get apiClient =>
      _phase == DashboardPhase.online ? _client : null;

  /// After a 401 from [apiClient]: re-reads the API token over BLE and
  /// replaces the client. True when that worked (retry once).
  Future<bool> refreshApiToken() => _tryRefreshToken();

  /// BLE, when [transport] is HTTP (the Pi may move to a network the phone
  /// can't reach).
  WifiTransport? get fallbackTransport =>
      _phase == DashboardPhase.online ? bleTransport : null;

  /// Whether the Free action applies to [iface]: a Wi-Fi interface that
  /// isn't free, while some *other* Wi-Fi/Ethernet interface is connected
  /// with a private (RFC1918) IPv4 and isn't free itself. Mirrors the
  /// backend's safety rule; the backend stays authoritative.
  bool canFree(NetInterface iface) {
    final status = _status;
    if (!_hasDataPhase || status == null || _networkManagerDown) return false;
    if (iface.free ||
        iface.kind != InterfaceKind.wifi ||
        iface.state == InterfaceState.unavailable) {
      return false;
    }
    return status.interfaces.any(
      (o) =>
          o.name != iface.name && !o.free && o.isConnected && isRfc1918(o.ipv4),
    );
  }

  /// Whether the app talks HTTP to the Pi over [iface]'s IP, so freeing it
  /// cuts that path (the app then reconnects over another interface).
  bool carriesAppIp(NetInterface iface) {
    final ip = iface.ipv4;
    return _phase == DashboardPhase.online &&
        ip != null &&
        (ip == _clientHost || ip == _info?.ip);
  }

  /// Frees [iface] (HTTP when online, else BLE), then reloads. Returns a
  /// user-facing error, or null on success (or when nothing ran).
  Future<String?> free(String iface) => _setFree(iface, free: true);

  /// Makes a freed [iface] usable again, then reloads. Returns a
  /// user-facing error, or null.
  Future<String?> unfree(String iface) => _setFree(iface, free: false);

  Future<String?> _setFree(String iface, {required bool free}) async {
    if (_closed || _freeingIface != null || !_hasDataPhase) return null;
    final before = _status?.interface(iface);
    final viaHttp = _phase == DashboardPhase.online && _client != null;
    // Captured before the call: afterwards the client may be gone.
    final carried = before != null && carriesAppIp(before);
    _freeingIface = iface;
    _notify();
    String? error;
    try {
      final t = transport;
      try {
        if (free) {
          await t.free(iface);
        } else {
          await t.unfree(iface);
        }
      } on WifiTransportException catch (e) {
        if (viaHttp &&
            free &&
            carried &&
            e.kind == WifiTransportErrorKind.unreachable) {
          // The freed interface carried the app's HTTP path, so the response
          // was lost. The reload re-reads Info over BLE and rebuilds the
          // client for the Pi's new IP.
          debugPrint('Dashboard: lost HTTP while freeing $iface, reloading');
        } else {
          debugPrint(
            'Dashboard: ${free ? 'free' : 'unfree'} failed '
            '(${e.kind.name})',
          );
          error = freeErrorText(e, iface, free: free);
        }
      }
      if (_closed) return error;
      await _load();
    } finally {
      _freeingIface = null;
      _notify();
    }
    return error;
  }

  // -------------------------------------------------------------------------

  Future<void> _afterAuth() async {
    unawaited(_changedSub?.cancel());
    if (_closed) return;
    _changedSub = _link.onChanged.listen(
      (_) => refresh(),
      onError: (Object e) => debugPrint('Dashboard: Changed failed: $e'),
    );
    await _load();
  }

  Future<void> _load() async {
    final generation = ++_generation;
    if (_status == null) {
      _phase = DashboardPhase.loading;
    } else {
      _refreshing = true;
    }
    _notify();

    try {
      final info = await _ble(_link.readInfo);
      if (_stale(generation)) return;
      _info = info;
      final ip = info.ip;
      if (ip == null) {
        _closeClient();
        final status = await _bleStatus(info);
        if (_stale(generation)) return;
        _show(
          DashboardPhase.noNetwork,
          status ?? _emptyStatus(info),
          networkManagerDown: status == null,
        );
        return;
      }

      await _ensureClient(ip, info.port);
      if (_stale(generation)) return;
      try {
        final status = await _httpNetwork();
        if (_stale(generation)) return;
        _show(DashboardPhase.online, status);
      } on PiApiException catch (e) {
        if (_stale(generation)) return;
        switch (e.kind) {
          case PiApiErrorKind.unauthorized:
            _fail("The Pi rejected the app's API token. Try again.");
          case PiApiErrorKind.unavailable:
            // The API works; NetworkManager doesn't. Don't fall back to BLE,
            // which reports the same.
            _show(
              DashboardPhase.online,
              _emptyStatus(info),
              networkManagerDown: true,
            );
          case PiApiErrorKind.unreachable:
            debugPrint('Dashboard: Pi unreachable over HTTP, using BLE');
            final status = await _bleStatus(info);
            if (_stale(generation)) return;
            _show(
              DashboardPhase.unreachable,
              status ?? _emptyStatus(info),
              networkManagerDown: status == null,
            );
          case PiApiErrorKind.busy ||
              PiApiErrorKind.conflict ||
              PiApiErrorKind.notFound ||
              PiApiErrorKind.invalid ||
              PiApiErrorKind.protocol:
            debugPrint('Dashboard: HTTP failed (${e.kind.name})');
            _fail("The Pi's API sent an unexpected answer. Retry.");
        }
      }
    } on PiAuthRejected {
      if (_stale(generation)) return;
      _askPin('The saved PIN was rejected. Enter the PIN.');
    } on PiLinkError catch (e) {
      if (_stale(generation)) return;
      _fail(linkErrorText(e));
    }
  }

  void _show(
    DashboardPhase phase,
    NetworkStatus status, {
    bool networkManagerDown = false,
  }) {
    _phase = phase;
    _status = status;
    _networkManagerDown = networkManagerDown;
    _error = null;
    _refreshing = false;
    _notify();
  }

  NetworkStatus _emptyStatus(PiInfo info) => NetworkStatus(
    hostname: pi.name,
    version: info.version,
    primaryIp: info.ip,
    port: info.port,
    interfaces: const [],
  );

  /// The network status over BLE, or null when the Pi reports that
  /// NetworkManager is unavailable.
  Future<NetworkStatus?> _bleStatus(PiInfo info) async {
    final List<NetInterface> interfaces;
    try {
      interfaces = await _ble(_link.wifiStatus);
    } on PiLinkError catch (e) {
      if (e.kind == PiLinkErrorKind.remote &&
          e.remoteCode == PiRemoteError.unavailable) {
        debugPrint('Dashboard: NetworkManager unavailable on the Pi');
        return null;
      }
      rethrow;
    }
    return NetworkStatus(
      hostname: pi.name,
      version: info.version,
      primaryIp: info.ip,
      port: info.port,
      interfaces: List.unmodifiable(interfaces),
    );
  }

  /// `GET /network`; on a 401 re-reads the token over BLE once and retries.
  Future<NetworkStatus> _httpNetwork() async {
    final client = _client;
    if (client == null) {
      throw const PiApiException(PiApiErrorKind.unreachable, 'Closed.');
    }
    try {
      return await client.network();
    } on PiApiException catch (e) {
      if (e.kind != PiApiErrorKind.unauthorized) rethrow;
      debugPrint('Dashboard: token rejected, re-reading it over BLE');
      await _refreshToken();
      final client = _client;
      if (client == null) {
        throw const PiApiException(PiApiErrorKind.unreachable, 'Closed.');
      }
      return await client.network();
    }
  }

  Future<void> _ensureClient(String host, int port) async {
    var token = _clientToken;
    if (token == null) {
      try {
        token = await _secrets.readToken(pi.id);
      } catch (e) {
        debugPrint('Dashboard: reading the stored token failed');
      }
    }
    token ??= await _readAndStoreToken();
    if (_client != null &&
        _clientHost == host &&
        _clientPort == port &&
        _clientToken == token) {
      return;
    }
    _setClient(host, port, token);
  }

  void _setClient(String host, int port, String token) {
    if (_closed) return;
    _client?.close();
    _client = _apiClientFactory(host, port, token);
    _clientHost = host;
    _clientPort = port;
    _clientToken = token;
  }

  void _closeClient() {
    _client?.close();
    _client = null;
    _clientHost = null;
    _clientPort = null;
  }

  Future<String> _readAndStoreToken() async {
    final token = await _ble(_link.readToken);
    try {
      await _secrets.writeToken(pi.id, token);
    } catch (e) {
      debugPrint('Dashboard: storing the token failed');
    }
    return token;
  }

  Future<void> _refreshToken() async {
    final token = await _readAndStoreToken();
    final host = _clientHost;
    final port = _clientPort;
    if (_closed || host == null || port == null) return;
    _setClient(host, port, token);
  }

  Future<bool> _tryRefreshToken() async {
    try {
      await _refreshToken();
      return true;
    } catch (e) {
      debugPrint('Dashboard: refreshing the token failed');
      return false;
    }
  }

  /// Runs a BLE [op]; when the authorization expired, writes the stored PIN
  /// again and retries once.
  Future<T> _ble<T>(Future<T> Function() op) async {
    try {
      return await op();
    } on PiLinkError catch (e) {
      if (e.kind != PiLinkErrorKind.unauthorized) rethrow;
      await _reauthenticate();
      return await op();
    }
  }

  Future<void> _reauthenticate() async {
    String? pin;
    try {
      pin = await _secrets.readPin(pi.id);
    } catch (e) {
      debugPrint('Dashboard: reading the stored PIN failed');
    }
    if (pin == null) throw const PiAuthRejected();
    try {
      await _link.authenticate(pin);
    } on PiAuthRejected {
      await _forgetPin();
      rethrow;
    }
  }

  Future<void> _forgetPin() async {
    try {
      await _secrets.deletePin(pi.id);
    } catch (e) {
      debugPrint('Dashboard: deleting the stored PIN failed');
    }
  }

  void _askPin(String message) {
    _phase = DashboardPhase.needsPin;
    _pinError = message;
    _refreshing = false;
    _notify();
  }

  void _fail(String message) {
    _phase = DashboardPhase.failed;
    _error = message;
    _refreshing = false;
    _notify();
  }

  void _onLinkLost() {
    if (_closed || _phase == DashboardPhase.failed) return;
    debugPrint('Dashboard: BLE link lost');
    _generation++;
    unawaited(_changedSub?.cancel());
    _changedSub = null;
    _fail('Lost the Bluetooth connection to the Pi.');
  }

  bool _stale(int generation) => _closed || generation != _generation;

  /// Not awaited: a cancel future may never complete in some zones, and
  /// nothing depends on it.
  void _cancelSubs() {
    unawaited(_stateSub?.cancel());
    unawaited(_changedSub?.cancel());
    _stateSub = null;
    _changedSub = null;
  }

  void _notify() {
    if (!_closed) notifyListeners();
  }

  /// Stops all work and disconnects BLE, e.g. when the page is popped (before
  /// its exit animation ends). The controller then stays as it is.
  void close() {
    if (_closed) return;
    _closed = true;
    _cancelSubs();
    unawaited(_link.disconnect());
  }

  @override
  void dispose() {
    close();
    _closeClient();
    super.dispose();
  }
}

/// Whether [ip] is a dotted IPv4 address in a private (RFC1918) range:
/// 10.0.0.0/8, 172.16.0.0/12 or 192.168.0.0/16. Matches the backend's
/// `discovery::is_rfc1918`.
bool isRfc1918(String? ip) {
  if (ip == null) return false;
  final parts = ip.split('.');
  if (parts.length != 4) return false;
  final o = <int>[];
  for (final p in parts) {
    final v = int.tryParse(p);
    if (v == null || v < 0 || v > 255) return false;
    o.add(v);
  }
  return o[0] == 10 ||
      (o[0] == 172 && o[1] >= 16 && o[1] <= 31) ||
      (o[0] == 192 && o[1] == 168);
}

/// Short user-facing text for a failed free ([free] true) or unfree of
/// [iface].
///
/// A conflict on free is the "no other connected interface" rule unless
/// the server's message (HTTP only) says `hotspot is on`. Over BLE only the
/// `conflict` code arrives, so a free conflict keeps the "connect another
/// interface" text. Unfree has no such rule: its conflict is always the
/// hotspot.
String freeErrorText(
  WifiTransportException e,
  String iface, {
  required bool free,
}) {
  if (e.resetInProgress) return resetInProgressText;
  if (isHotspotOnConflict(e) ||
      (!free && e.kind == WifiTransportErrorKind.conflict)) {
    return 'Turn off the hotspot on $iface first.';
  }
  return switch (e.kind) {
    WifiTransportErrorKind.conflict => 'Connect another interface first.',
    _ => transportErrorText(e, iface),
  };
}

/// Short user-facing text for a BLE failure.
String linkErrorText(PiLinkError e) => switch (e.kind) {
  PiLinkErrorKind.bluetoothOff => 'Bluetooth is off. Turn it on and retry.',
  PiLinkErrorKind.permissionDenied =>
    'Bluetooth permission needed. Allow it in Settings and retry.',
  PiLinkErrorKind.notFound =>
    "This Pi doesn't offer the network service. Update its software.",
  PiLinkErrorKind.pairingFailed =>
    'Pairing failed. Retry and accept the pairing request.',
  PiLinkErrorKind.timeout => "The Pi didn't answer. Move closer and retry.",
  PiLinkErrorKind.disconnected => 'Lost the Bluetooth connection to the Pi.',
  PiLinkErrorKind.unauthorized ||
  PiLinkErrorKind.protocol ||
  PiLinkErrorKind.remote ||
  PiLinkErrorKind.failed => 'Bluetooth error. Retry.',
};
