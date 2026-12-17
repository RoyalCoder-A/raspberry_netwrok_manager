import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../api/pi_api_client.dart';
import '../../models/network.dart';
import '../../net/phone_wifi.dart';
import 'wifi_transport.dart';

/// What the network picker shows.
enum PickerPhase {
  /// The scan list (and the phone's network shortcut).
  browsing,

  /// A connect was sent; polling the interface for the outcome.
  connecting,

  /// The interface is on the new network.
  succeeded,

  /// The Pi reported a failure (see [NetworkPickerController.error] and
  /// [NetworkPickerController.reverted]).
  failed,

  /// No outcome within the poll timeout.
  timedOut,
}

/// Short user-facing text for a connect error code.
String connectErrorText(WifiConnectError? error) => switch (error) {
  WifiConnectError.wrongPassword => 'Wrong password.',
  WifiConnectError.notFound => 'Network not found.',
  WifiConnectError.timeout => 'Timed out.',
  WifiConnectError.failed || null => "Couldn't connect.",
};

/// Whether [e] is the server's `hotspot is on` conflict (HTTP carries the
/// message; BLE only the `conflict` code).
bool isHotspotOnConflict(WifiTransportException e) =>
    e.message.toLowerCase().contains('hotspot is on');

/// Short user-facing text for a failed scan or connect (or anything but a
/// free, see `freeErrorText`).
///
/// A conflict outside free can only be the hotspot rule (the "no other
/// connected interface" rule applies to free only), so it reads as such
/// even over BLE, where the Pi sends just the `conflict` code.
String transportErrorText(WifiTransportException e, String iface) =>
    switch (e.kind) {
      _ when e.resetInProgress => resetInProgressText,
      WifiTransportErrorKind.busy =>
        isHotspotOnConflict(e)
            ? 'Turn off the hotspot on $iface first.'
            : '$iface is already switching networks. Wait for it to finish, '
                  'then try again.',
      WifiTransportErrorKind.conflict =>
        'Turn off the hotspot on $iface first.',
      WifiTransportErrorKind.unreachable => "Can't reach the Pi. Try again.",
      WifiTransportErrorKind.notFound => '$iface was not found on the Pi.',
      WifiTransportErrorKind.invalid =>
        'The Pi rejected the network name or password.',
      WifiTransportErrorKind.unavailable =>
        'NetworkManager is not running on the Pi.',
      WifiTransportErrorKind.unauthorized =>
        'The Pi rejected this app. Go back and open the Pi again.',
      WifiTransportErrorKind.failed => 'Something went wrong. Try again.',
    };

/// State of the network picker for one Wi-Fi interface.
///
/// Scans over [transport]. After a connect it polls the interface every
/// [pollInterval] for at most [pollTimeout] of wall time, counting the
/// status calls themselves (plus at most one [pollInterval]). If polling can't reach the Pi
/// (it moved to a network the phone isn't on), it continues over
/// [fallback] (BLE), when given.
class NetworkPickerController extends ChangeNotifier {
  NetworkPickerController({
    required this.iface,
    required this._transport,
    this.fallback,
    required this._phoneWifi,
    this.pollInterval = const Duration(seconds: 2),
    this.pollTimeout = const Duration(seconds: 45),
  });

  final String iface;
  final WifiTransport? fallback;
  final PhoneWifi _phoneWifi;
  final Duration pollInterval;
  final Duration pollTimeout;

  WifiTransport _transport;

  Timer? _timer;
  bool _disposed = false;
  int _scanGeneration = 0;

  String? _phoneSsid;
  List<WifiNetwork> _networks = const [];
  bool _scanning = false;
  String? _scanError;
  String? _requestError;
  PickerPhase _phase = PickerPhase.browsing;
  String? _target;
  WifiConnectError? _error;
  bool _reverted = false;
  bool _attempted = false;

  /// The phone's SSID, or null when unknown (shortcut hidden).
  String? get phoneSsid => _phoneSsid;

  /// Latest scan result, strongest first.
  List<WifiNetwork> get networks => _networks;

  bool get scanning => _scanning;

  /// Why the latest scan failed, if it did.
  String? get scanError => _scanError;

  /// Why the latest connect request couldn't be sent, if it couldn't.
  String? get requestError => _requestError;

  PickerPhase get phase => _phase;

  /// SSID of the latest connect.
  String? get target => _target;

  /// Error code of a [PickerPhase.failed] connect.
  WifiConnectError? get error => _error;

  /// Whether the Pi went back to the previous network after a failure.
  bool get reverted => _reverted;

  /// Whether a connect was sent to the Pi; the dashboard then reloads.
  bool get attempted => _attempted;

  /// Whether the transport switched to [fallback].
  bool get usingFallback => fallback != null && identical(_transport, fallback);

  /// Reads the phone's SSID and scans.
  Future<void> start() async {
    await Future.wait([_readPhoneSsid(), rescan()]);
  }

  Future<void> _readPhoneSsid() async {
    final ssid = await _phoneWifi.currentSsid();
    if (_disposed) return;
    _phoneSsid = ssid;
    _notify();
  }

  /// Scans again. Only the newest scan's result is kept.
  Future<void> rescan() async {
    if (_disposed) return;
    final generation = ++_scanGeneration;
    _scanning = true;
    _notify();
    try {
      final networks = await _transport.scan(iface);
      if (_disposed || generation != _scanGeneration) return;
      _networks = List.unmodifiable(networks);
      _scanError = null;
    } on WifiTransportException catch (e) {
      if (_disposed || generation != _scanGeneration) return;
      debugPrint('NetworkPicker: scan failed: ${e.kind.name}');
      _scanError = transportErrorText(e, iface);
    }
    _scanning = false;
    _notify();
  }

  /// Whether [ssid] needs a password. Unknown networks (e.g. the phone's
  /// network when the scan didn't list it) are assumed secure.
  bool isSecure(String ssid) {
    for (final n in _networks) {
      if (n.ssid == ssid) return n.secure;
    }
    return true;
  }

  /// Sends the connect, then polls until the outcome or the timeout.
  ///
  /// [password] null or empty means an open network.
  Future<void> connect(String ssid, String? password) async {
    if (_disposed || _phase == PickerPhase.connecting) return;
    _target = ssid;
    _error = null;
    _reverted = false;
    _requestError = null;
    _phase = PickerPhase.connecting;
    _notify();

    try {
      await _transport.connect(iface, ssid, password);
    } on WifiTransportException catch (e) {
      if (_disposed) return;
      debugPrint('NetworkPicker: connect failed: ${e.kind.name}');
      if (e.kind == WifiTransportErrorKind.unreachable &&
          fallback != null &&
          !usingFallback) {
        _transport = fallback!;
      }
      _requestError = transportErrorText(e, iface);
      _phase = PickerPhase.browsing;
      _notify();
      return;
    }
    if (_disposed) return;
    _attempted = true;
    _notify();
    await _poll(ssid);
  }

  Future<void> _poll(String ssid) async {
    var waited = Duration.zero;
    while (waited < pollTimeout) {
      await _sleep(pollInterval);
      if (_disposed) return;
      waited += pollInterval;
      // A status call may take seconds (HTTP timeout, BLE paging): count it,
      // and bound it by what's left of the budget (the poll at the deadline
      // gets one interval), so the whole wait stays within
      // pollTimeout + pollInterval.
      final remaining = pollTimeout - waited;
      final budget = remaining > pollInterval ? remaining : pollInterval;
      final started = DateTime.now();
      NetInterface? status;
      try {
        status = await _transport.status(iface).timeout(budget);
      } on TimeoutException {
        if (_disposed) return;
        break;
      } on WifiTransportException catch (e) {
        waited += _elapsedSince(started);
        if (_disposed) return;
        if (e.kind == WifiTransportErrorKind.unreachable &&
            fallback != null &&
            !usingFallback) {
          debugPrint('NetworkPicker: Pi unreachable, polling over Bluetooth');
          _transport = fallback!;
        }
        continue;
      }
      waited += _elapsedSince(started);
      if (_disposed) return;
      if (status != null && _settle(status, ssid)) return;
    }
    if (_disposed) return;
    _phase = PickerPhase.timedOut;
    _notify();
  }

  Duration _elapsedSince(DateTime started) {
    final d = DateTime.now().difference(started);
    return d.isNegative ? Duration.zero : d;
  }

  /// Waits [d]; never completes once disposed (the timer is cancelled).
  Future<void> _sleep(Duration d) {
    final done = Completer<void>();
    _timer = Timer(d, done.complete);
    return done.future;
  }

  /// Applies a polled [status]; true when the connect has an outcome.
  bool _settle(NetInterface status, String ssid) {
    final op = status.operation;
    if (op != null && op.ssid == ssid) {
      switch (op.state) {
        case WifiOperationState.connecting:
          return false;
        case WifiOperationState.succeeded:
          _phase = PickerPhase.succeeded;
        case WifiOperationState.failed:
          _phase = PickerPhase.failed;
          _error = op.error;
          _reverted = op.reverted;
      }
      _notify();
      return true;
    }
    if (op == null && status.isConnected && status.ssid == ssid) {
      _phase = PickerPhase.succeeded;
      _notify();
      return true;
    }
    return false;
  }

  /// Back to the scan list after a failure.
  void backToList() {
    if (_phase == PickerPhase.connecting) return;
    _phase = PickerPhase.browsing;
    _notify();
    rescan();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    super.dispose();
  }
}
