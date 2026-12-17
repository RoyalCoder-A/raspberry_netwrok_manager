import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';

import '../models/network.dart';
import 'presence_scanner.dart';

// BLE GATT client for one Pi (see `backend/README.md`, "BLE GATT contract"
// and "Wi-Fi over BLE").
//
// Never logs or puts into an error message the PIN, the API token or a Wi-Fi
// password: debug output only names the operation and the error kind.

/// The rpi-netmgr GATT characteristics used by [PiLink].
enum PiCharacteristic {
  /// Write the PIN (UTF-8). Encrypted.
  auth('c995da7b-86ce-4f0a-ab3d-74b4ce7f0ce7'),

  /// Read `{"ip","port","version"}`. Encrypted, PIN-gated.
  info('7a1f3e51-1df0-4622-ad4b-8c678091a806'),

  /// Notify: 4-byte LE `u32` counter, bumped when Info changes.
  changed('6aca32c7-3df0-47be-80b1-e9451d2a4880'),

  /// Read the HTTP API token (64 hex chars). Encrypted, PIN-gated.
  token('0dc1b7a4-cc59-477e-b9c6-7e294d73d4d4'),

  /// Write a JSON Wi-Fi command (≤ 512 B, long writes). Encrypted, PIN-gated.
  wifiCommand('beca2b18-bfaa-4155-acaf-9545ec06f48c'),

  /// Read the result of this device's last command (≤ 512 B). Encrypted,
  /// PIN-gated.
  wifiResult('9f0d6784-dd13-4139-8edc-43f71049669c');

  const PiCharacteristic(this.uuid);

  final String uuid;
}

/// ATT error "Insufficient Authorization". BlueZ answers `NotAuthorized`
/// (wrong PIN, lockout, or a PIN-gated access without auth) with it.
const attInsufficientAuthorization = 0x08;

/// ATT errors that mean the link isn't encrypted/bonded (pairing rejected or
/// failed): Insufficient Authentication, Insufficient Encryption, and
/// Android's `GATT_AUTH_FAIL`.
const _attPairingErrors = {0x05, 0x0f, 0x89};

/// Maximum size of a WifiCommand value.
const _maxCommandBytes = 512;

/// The `pages` limit the Pi keeps (README: "At most 128 pages are kept").
const _maxPages = 128;

// ---------------------------------------------------------------------------
// Public API
// ---------------------------------------------------------------------------

/// Why a [PiLink] operation failed.
enum PiLinkErrorKind {
  /// Bluetooth is off.
  bluetoothOff,

  /// Bluetooth permission is missing.
  permissionDenied,

  /// The device doesn't expose the rpi-netmgr service or one of its
  /// characteristics (not an rpi-netmgr Pi, or an older backend).
  notFound,

  /// Pairing (bonding) was rejected or failed, so the encrypted
  /// characteristics can't be used. Retry and accept the pairing prompt.
  pairingFailed,

  /// The link isn't connected, or dropped during the operation.
  disconnected,

  /// The connection or the operation timed out.
  timeout,

  /// A PIN-gated access was rejected: not authenticated on this connection,
  /// or the authorization expired. Call [PiLink.authenticate] again.
  unauthorized,

  /// The Pi answered with something that doesn't match the contract.
  protocol,

  /// The Pi rejected a Wi-Fi command; see [PiLinkError.remoteCode].
  remote,

  /// Any other failure.
  failed,
}

/// Remote error codes of the WifiResult characteristic
/// ([PiLinkError.remoteCode] when the kind is [PiLinkErrorKind.remote]).
abstract final class PiRemoteError {
  static const invalidInput = 'invalid_input';
  static const notFound = 'not_found';
  static const busy = 'busy';

  /// `free` refused: no other Wi-Fi/Ethernet interface is connected.
  static const conflict = 'conflict';
  static const unavailable = 'unavailable';
  static const unauthorized = 'unauthorized';
  static const badCommand = 'bad_command';
  static const tooLarge = 'too_large';
}

/// A [PiLink] operation failed. [message] never contains secrets.
class PiLinkError implements Exception {
  const PiLinkError(this.kind, this.message, {this.remoteCode});

  final PiLinkErrorKind kind;
  final String message;

  /// The Pi's error code (see [PiRemoteError]) when [kind] is
  /// [PiLinkErrorKind.remote].
  final String? remoteCode;

  @override
  String toString() =>
      'PiLinkError(${kind.name}'
      '${remoteCode == null ? '' : ': $remoteCode'}, $message)';
}

/// The Pi rejected the PIN: wrong PIN, or this phone (or every phone) is
/// locked out after too many wrong PINs.
class PiAuthRejected implements Exception {
  const PiAuthRejected();

  @override
  String toString() => 'PiAuthRejected';
}

/// A BLE GATT link to one Pi.
///
/// Typical use: [connect] → [authenticate] → [readInfo] / [readToken] →
/// listen to [onChanged]; when the Pi has no reachable IP, manage Wi-Fi with
/// [wifiStatus], [wifiScan] and [wifiConnect]. Call [disconnect] when done.
///
/// Operations are serialized: at most one GATT command is in flight per link.
/// Every operation except [connect] throws [PiLinkError] with
/// [PiLinkErrorKind.disconnected] when the link isn't connected.
abstract class PiLink {
  /// Connects to the Pi with BLE remote id [bleId], requests MTU 517
  /// (Android) and discovers the rpi-netmgr characteristics.
  ///
  /// Calling it again (e.g. a retry) drops the previous connection first.
  /// Throws [PiLinkError] (`bluetoothOff`, `permissionDenied`, `timeout`,
  /// `notFound`, `disconnected` if [disconnect] was called meanwhile,
  /// `failed`).
  Future<void> connect(
    String bleId, {
    Duration timeout = const Duration(seconds: 15),
  });

  /// Writes [pin] to Auth. The first encrypted write triggers the OS pairing
  /// prompt ("Just Works").
  ///
  /// Throws [PiAuthRejected] on a wrong PIN or lockout, [PiLinkError]
  /// otherwise (e.g. `pairingFailed`).
  Future<void> authenticate(String pin);

  /// Reads Info. [PiInfo.ip] is null when the Pi has no network address.
  Future<PiInfo> readInfo();

  /// Reads the HTTP API token (64 hex chars).
  Future<String> readToken();

  /// One event per Changed notification ("re-read Info").
  ///
  /// Listening enables notifications on the Pi; cancelling the last listener
  /// disables them. The stream belongs to the current connection: it closes
  /// on [disconnect] or when the link drops, so subscribe after [connect].
  /// Before [connect] it's an empty stream. Errors enabling notifications are
  /// delivered as [PiLinkError] events.
  Stream<void> get onChanged;

  /// All interfaces of the Pi (Wi-Fi command `status`, all pages).
  Future<List<NetInterface>> wifiStatus();

  /// Wi-Fi networks seen by [iface] (command `scan`, all pages). Takes a few
  /// seconds.
  Future<List<WifiNetwork>> wifiScan(String iface);

  /// Starts switching [iface] to [ssid]. [password] null or empty means an
  /// open network. Returns the `connecting` operation; poll [wifiStatus] for
  /// the outcome.
  Future<WifiOperation> wifiConnect(
    String iface,
    String ssid,
    String? password,
  );

  /// Frees [iface] (command `free`): disconnects it and keeps it disconnected,
  /// reserved for later use. Returns the updated interface. The Pi rejects it
  /// with remote code [PiRemoteError.conflict] when no other interface is
  /// connected, or [PiRemoteError.busy] while a connect runs on [iface].
  Future<NetInterface> wifiFree(String iface);

  /// Lets [iface] autoconnect again (command `unfree`). Returns the updated
  /// interface.
  Future<NetInterface> wifiUnfree(String iface);

  /// Whether the link is connected (set by [connect], cleared by
  /// [disconnect] or a dropped link).
  bool get isConnected;

  /// Emits `true` after [connect] succeeds and `false` when the link is
  /// disconnected or drops. Broadcast; doesn't replay the current value
  /// (use [isConnected]).
  Stream<bool> get connectionState;

  /// Disconnects, cancels the Changed subscription and closes [onChanged].
  /// In-flight operations fail with `disconnected`. Idempotent, never throws.
  Future<void> disconnect();
}

/// [PiLink] using flutter_blue_plus.
class FlutterBluePlusPiLink extends PlatformPiLink {
  FlutterBluePlusPiLink() : super(const _FbpGattPlatform());
}

// ---------------------------------------------------------------------------
// Platform seam
// ---------------------------------------------------------------------------

/// How a [GattPlatform] call failed.
enum GattFailure {
  /// The peer answered with an ATT/GATT error; see [GattException.code].
  att,
  bluetoothOff,
  permissionDenied,
  timeout,
  disconnected,

  /// Service or characteristic missing.
  missing,
  other,
}

/// Error thrown by [GattPlatform] and [GattSession].
class GattException implements Exception {
  const GattException(this.failure, {this.code, this.message = ''});

  final GattFailure failure;

  /// ATT/GATT status for [GattFailure.att].
  final int? code;
  final String message;

  @override
  String toString() => 'GattException(${failure.name}, code: $code, $message)';
}

/// Opens GATT sessions. Implementations throw [GattException] only.
abstract class GattPlatform {
  /// Connects to [bleId], requests a large MTU where supported, discovers
  /// services and checks that every [PiCharacteristic] exists (else
  /// [GattFailure.missing]). Cleans up after itself on failure.
  Future<GattSession> connect(String bleId, {required Duration timeout});
}

/// One connected GATT session. Methods throw [GattException] only.
abstract class GattSession {
  /// Connection state; may emit the current value on listen. `false` means
  /// the link dropped.
  Stream<bool> get connectionState;

  /// Reads the full value (long read).
  Future<List<int>> read(PiCharacteristic c);

  /// Writes with response; values above MTU - 3 use a long write.
  Future<void> write(PiCharacteristic c, List<int> value);

  /// Notification values of [c] (after [setNotify]).
  Stream<List<int>> notifications(PiCharacteristic c);

  Future<void> setNotify(PiCharacteristic c, bool enabled);

  Future<void> disconnect();
}

/// [PiLink] on top of a [GattPlatform].
class PlatformPiLink implements PiLink {
  PlatformPiLink(
    this._platform, {
    this.pollInterval = const Duration(milliseconds: 500),
    this.queryTimeout = const Duration(seconds: 20),
    this.connectAckTimeout = const Duration(seconds: 10),
    this.pageTimeout = const Duration(seconds: 5),
  });

  final GattPlatform _platform;

  /// Delay between WifiResult reads while a command is pending.
  final Duration pollInterval;

  /// Overall timeout for `status` and `scan` (first page).
  final Duration queryTimeout;

  /// Timeout for the acknowledgement of the `connect`, `free` and `unfree`
  /// commands.
  final Duration connectAckTimeout;

  /// Timeout for each `page` command.
  final Duration pageTimeout;

  GattSession? _session;
  StreamSubscription<bool>? _stateSub;
  _ChangedFeed? _changed;

  /// Bumped by every connect/disconnect, so a connect that finishes after
  /// [disconnect] is undone.
  int _generation = 0;

  Future<void> _tail = Future<void>.value();

  final _connectionState = StreamController<bool>.broadcast();

  @override
  bool get isConnected => _session != null;

  @override
  Stream<bool> get connectionState => _connectionState.stream;

  @override
  Stream<void> get onChanged => _changed?.stream ?? const Stream<void>.empty();

  // -- lifecycle ------------------------------------------------------------

  @override
  Future<void> connect(
    String bleId, {
    Duration timeout = const Duration(seconds: 15),
  }) async {
    await disconnect();
    final generation = _generation;
    await _serial(() async {
      if (generation != _generation) throw _disconnectedError();
      final GattSession session;
      try {
        session = await _platform.connect(bleId, timeout: timeout);
      } on GattException catch (e) {
        throw _log('connect', _errorFor(e));
      }
      if (generation != _generation) {
        // disconnect() was called while connecting.
        await _disconnectQuietly(session);
        throw _disconnectedError();
      }
      _session = session;
      _changed = _newChangedFeed(session);
      _stateSub = session.connectionState.listen((connected) {
        if (!connected) unawaited(_drop(session));
      }, onError: (Object _) => unawaited(_drop(session)));
      _connectionState.add(true);
    });
  }

  @override
  Future<void> disconnect() async {
    _generation++;
    final session = _session;
    if (session == null) return;
    await _teardown(session);
  }

  Future<void> _drop(GattSession session) async {
    if (!identical(_session, session)) return;
    debugPrint('PiLink: link dropped');
    _generation++;
    await _teardown(session);
  }

  Future<void> _teardown(GattSession session) async {
    _session = null;
    final stateSub = _stateSub;
    final changed = _changed;
    _stateSub = null;
    _changed = null;
    _connectionState.add(false);
    await stateSub?.cancel();
    await changed?.close();
    await _disconnectQuietly(session);
  }

  Future<void> _disconnectQuietly(GattSession session) async {
    try {
      await session.disconnect();
    } catch (e) {
      debugPrint('PiLink: disconnect failed');
    }
  }

  _ChangedFeed _newChangedFeed(GattSession session) =>
      _ChangedFeed(session, () => identical(_session, session));

  // -- auth, info, token ----------------------------------------------------

  @override
  Future<void> authenticate(String pin) {
    if (pin.isEmpty) {
      return Future.error(ArgumentError.value('', 'pin', 'must not be empty'));
    }
    return _serial(() async {
      final s = _requireSession();
      try {
        await s.write(PiCharacteristic.auth, utf8.encode(pin));
      } on GattException catch (e) {
        _ensureCurrent(s);
        if (e.failure == GattFailure.att &&
            e.code == attInsufficientAuthorization) {
          debugPrint('PiLink: authenticate rejected');
          throw const PiAuthRejected();
        }
        throw _log('authenticate', _errorFor(e));
      }
      _ensureCurrent(s);
    });
  }

  @override
  Future<PiInfo> readInfo() => _serial(() async {
    final s = _requireSession();
    final bytes = await _gatt(
      s,
      'readInfo',
      () => s.read(PiCharacteristic.info),
    );
    try {
      return PiInfo.fromBytes(bytes);
    } on FormatException catch (e) {
      throw _log('readInfo', _protocol('Invalid Info value: ${e.message}'));
    }
  });

  static final _tokenPattern = RegExp(r'^[0-9a-fA-F]{64}$');

  @override
  Future<String> readToken() => _serial(() async {
    final s = _requireSession();
    final bytes = await _gatt(
      s,
      'readToken',
      () => s.read(PiCharacteristic.token),
    );
    final String token;
    try {
      token = utf8.decode(bytes).trim();
    } on FormatException {
      throw _log('readToken', _protocol('Token is not valid UTF-8.'));
    }
    if (!_tokenPattern.hasMatch(token)) {
      throw _log('readToken', _protocol('Token has an unexpected format.'));
    }
    return token;
  });

  // -- Wi-Fi ----------------------------------------------------------------

  @override
  Future<List<NetInterface>> wifiStatus() => _serial(() async {
    final s = _requireSession();
    final items = await _paged(s, {'op': 'status'}, 'status');
    return List.unmodifiable(
      _parseItems(items, NetInterface.fromJson, 'status'),
    );
  });

  @override
  Future<List<WifiNetwork>> wifiScan(String iface) => _serial(() async {
    final s = _requireSession();
    final items = await _paged(s, {'op': 'scan', 'iface': iface}, 'scan');
    return List.unmodifiable(_parseItems(items, WifiNetwork.fromJson, 'scan'));
  });

  @override
  Future<WifiOperation> wifiConnect(
    String iface,
    String ssid,
    String? password,
  ) => _serial(() async {
    final s = _requireSession();
    final result = await _command(
      s,
      {
        'op': 'connect',
        'iface': iface,
        'ssid': ssid,
        'password': (password == null || password.isEmpty) ? null : password,
      },
      op: 'connect',
      timeout: connectAckTimeout,
    );
    final data = result['data'];
    if (data is! Map || !data.containsKey('operation')) {
      throw _log('connect', _protocol('Connect result has no operation.'));
    }
    try {
      return WifiOperation.fromJson(data['operation']);
    } on FormatException catch (e) {
      throw _log('connect', _protocol('Invalid operation: ${e.message}'));
    }
  });

  @override
  Future<NetInterface> wifiFree(String iface) => _ifaceCommand('free', iface);

  @override
  Future<NetInterface> wifiUnfree(String iface) =>
      _ifaceCommand('unfree', iface);

  /// Runs a single-page `{"op": op, "iface": iface}` command whose result
  /// data is `{"interface": {...}}`.
  Future<NetInterface> _ifaceCommand(String op, String iface) =>
      _serial(() async {
        final s = _requireSession();
        final result = await _command(
          s,
          {'op': op, 'iface': iface},
          op: op,
          timeout: connectAckTimeout,
        );
        try {
          return NetInterface.fromWrappedJson(result['data']);
        } on FormatException catch (e) {
          throw _log(op, _protocol('Invalid $op result: ${e.message}'));
        }
      });

  List<T> _parseItems<T>(
    List<Object?> items,
    T Function(Object?) parse,
    String op,
  ) {
    try {
      return [for (final i in items) parse(i)];
    } on FormatException catch (e) {
      throw _log(op, _protocol('Invalid $op item: ${e.message}'));
    }
  }

  /// Runs a paged command and returns the items of every page, in order.
  Future<List<Object?>> _paged(
    GattSession s,
    Map<String, Object?> command,
    String op,
  ) async {
    final first = await _command(s, command, op: op, timeout: queryTimeout);
    final pages = _pageCount(first, op, expectedPage: 0);
    final items = <Object?>[..._pageData(first, op)];
    for (var k = 1; k < pages; k++) {
      final next = await _command(
        s,
        {'op': 'page', 'page': k},
        op: op,
        page: k,
        timeout: pageTimeout,
      );
      if (_pageCount(next, op, expectedPage: k) != pages) {
        throw _log(op, _protocol('Page count changed while paging.'));
      }
      items.addAll(_pageData(next, op));
    }
    return items;
  }

  int _pageCount(
    Map<String, Object?> r,
    String op, {
    required int expectedPage,
  }) {
    final page = r['page'];
    final pages = r['pages'];
    if (page != expectedPage ||
        pages is! int ||
        pages < 1 ||
        pages > _maxPages ||
        expectedPage >= pages) {
      throw _log(op, _protocol('Unexpected page $page of $pages.'));
    }
    return pages;
  }

  List<Object?> _pageData(Map<String, Object?> r, String op) {
    final data = r['data'];
    if (data is! List) throw _log(op, _protocol('Page data is not a list.'));
    return data;
  }

  /// Writes [command] to WifiCommand, then reads WifiResult until it holds the
  /// final (not pending) result for [op] (and [page] for page commands).
  /// Results for another op are stale and ignored until [timeout].
  Future<Map<String, Object?>> _command(
    GattSession s,
    Map<String, Object?> command, {
    required String op,
    required Duration timeout,
    int? page,
  }) async {
    final logOp = page == null ? op : '$op page $page';
    final bytes = utf8.encode(jsonEncode(command));
    if (bytes.length > _maxCommandBytes) {
      throw _log(
        logOp,
        const PiLinkError(
          PiLinkErrorKind.remote,
          'Command is too large.',
          remoteCode: PiRemoteError.tooLarge,
        ),
      );
    }
    await _gatt(s, logOp, () => s.write(PiCharacteristic.wifiCommand, bytes));
    final watch = Stopwatch()..start();
    while (true) {
      final raw = await _gatt(
        s,
        logOp,
        () => s.read(PiCharacteristic.wifiResult),
      );
      final result = _decodeResult(raw, logOp);
      if (result != null && _isAnswer(result, op, page)) {
        if (result['ok'] == false) {
          final code = result['error'];
          throw _log(
            logOp,
            PiLinkError(
              PiLinkErrorKind.remote,
              'The Pi rejected the command.',
              remoteCode: code is String ? code : 'unknown',
            ),
          );
        }
        if (result['pending'] != true) return result;
      }
      if (watch.elapsed >= timeout) {
        throw _log(
          logOp,
          const PiLinkError(PiLinkErrorKind.timeout, 'No result in time.'),
        );
      }
      await Future<void>.delayed(pollInterval);
      _ensureCurrent(s);
    }
  }

  /// Decodes a WifiResult value; null when empty (nothing yet).
  Map<String, Object?>? _decodeResult(List<int> raw, String logOp) {
    if (raw.isEmpty) return null;
    final Object? json;
    try {
      json = jsonDecode(utf8.decode(raw));
    } on FormatException {
      throw _log(logOp, _protocol('WifiResult is not valid JSON.'));
    }
    if (json is! Map<String, Object?> || json['ok'] is! bool) {
      throw _log(logOp, _protocol('WifiResult has an unexpected shape.'));
    }
    return json;
  }

  /// Whether [r] answers the command for [op] (and [page]) rather than being
  /// a stale result of an earlier command.
  static bool _isAnswer(Map<String, Object?> r, String op, int? page) {
    final rop = r['op'];
    if (r['ok'] == false) {
      // `op` is null when the Pi couldn't parse the command; page commands
      // fail with op "page".
      return rop == null || rop == op || (page != null && rop == 'page');
    }
    if (rop != op) return false;
    if (page != null) return r['pending'] != true && r['page'] == page;
    return true;
  }

  // -- helpers ----------------------------------------------------------------

  /// Runs [op] after every previously queued operation has finished.
  Future<T> _serial<T>(Future<T> Function() op) {
    final previous = _tail;
    final done = Completer<void>();
    _tail = done.future;
    return () async {
      try {
        await previous;
        return await op();
      } finally {
        done.complete();
      }
    }();
  }

  GattSession _requireSession() {
    final s = _session;
    if (s == null) throw _disconnectedError();
    return s;
  }

  void _ensureCurrent(GattSession s) {
    if (!identical(_session, s)) throw _disconnectedError();
  }

  /// Runs a GATT call on [s], mapping [GattException] to [PiLinkError] and
  /// failing with `disconnected` if the session ended meanwhile.
  Future<T> _gatt<T>(
    GattSession s,
    String op,
    Future<T> Function() call,
  ) async {
    _ensureCurrent(s);
    final T value;
    try {
      value = await call();
    } on GattException catch (e) {
      _ensureCurrent(s);
      throw _log(op, _errorFor(e));
    }
    _ensureCurrent(s);
    return value;
  }

  static PiLinkError _disconnectedError() =>
      const PiLinkError(PiLinkErrorKind.disconnected, 'Not connected.');

  static PiLinkError _protocol(String message) =>
      PiLinkError(PiLinkErrorKind.protocol, message);

  static PiLinkError _log(String op, PiLinkError error) {
    debugPrint(
      'PiLink: $op failed: ${error.kind.name}'
      '${error.remoteCode == null ? '' : ' (${error.remoteCode})'}',
    );
    return error;
  }

  static PiLinkError _errorFor(GattException e) {
    switch (e.failure) {
      case GattFailure.att:
        if (e.code == attInsufficientAuthorization) {
          return const PiLinkError(
            PiLinkErrorKind.unauthorized,
            'Not authorized. Enter the PIN again.',
          );
        }
        if (_attPairingErrors.contains(e.code)) {
          return const PiLinkError(
            PiLinkErrorKind.pairingFailed,
            'Pairing failed or was rejected.',
          );
        }
        return PiLinkError(PiLinkErrorKind.failed, 'GATT error ${e.code}.');
      case GattFailure.bluetoothOff:
        return const PiLinkError(
          PiLinkErrorKind.bluetoothOff,
          'Bluetooth is off.',
        );
      case GattFailure.permissionDenied:
        return const PiLinkError(
          PiLinkErrorKind.permissionDenied,
          'Bluetooth permission is missing.',
        );
      case GattFailure.timeout:
        return const PiLinkError(PiLinkErrorKind.timeout, 'Timed out.');
      case GattFailure.disconnected:
        return _disconnectedError();
      case GattFailure.missing:
        return const PiLinkError(
          PiLinkErrorKind.notFound,
          'The device has no rpi-netmgr service.',
        );
      case GattFailure.other:
        return const PiLinkError(PiLinkErrorKind.failed, 'Bluetooth error.');
    }
  }
}

/// The Changed notifications of one session, exposed as a broadcast stream.
/// Notifications are enabled on the first listener and disabled when the
/// last one cancels.
class _ChangedFeed {
  _ChangedFeed(this._session, this._isCurrent) {
    _controller = StreamController<void>.broadcast(
      onListen: _start,
      onCancel: _stop,
    );
  }

  final GattSession _session;
  final bool Function() _isCurrent;
  late final StreamController<void> _controller;
  StreamSubscription<List<int>>? _sub;

  Stream<void> get stream => _controller.stream;

  void _start() {
    if (!_isCurrent()) return;
    _sub = _session
        .notifications(PiCharacteristic.changed)
        .listen((_) => _add(), onError: (Object _) {});
    _session.setNotify(PiCharacteristic.changed, true).catchError((Object e) {
      final error = e is GattException
          ? PlatformPiLink._errorFor(e)
          : const PiLinkError(
              PiLinkErrorKind.failed,
              'Enabling notifications failed.',
            );
      PlatformPiLink._log('subscribe', error);
      if (!_controller.isClosed) _controller.addError(error);
    });
  }

  void _add() {
    if (!_controller.isClosed) _controller.add(null);
  }

  Future<void> _stop() async {
    final sub = _sub;
    _sub = null;
    await sub?.cancel();
    if (_isCurrent()) {
      try {
        await _session.setNotify(PiCharacteristic.changed, false);
      } catch (_) {
        debugPrint('PiLink: disabling notifications failed');
      }
    }
  }

  /// Cancels the notification subscription and closes the stream.
  Future<void> close() async {
    final sub = _sub;
    _sub = null;
    await sub?.cancel();
    if (!_controller.isClosed) await _controller.close();
  }
}

// ---------------------------------------------------------------------------
// flutter_blue_plus implementation
// ---------------------------------------------------------------------------

/// Maps an error thrown by flutter_blue_plus to a [GattException].
GattException gattExceptionFor(Object error) {
  if (error is GattException) return error;
  if (error is FlutterBluePlusException) {
    final function = error.function;
    if (error.platform == ErrorPlatform.fbp) {
      final code = error.code;
      if (code == FbpErrorCode.timeout.index) {
        return GattException(GattFailure.timeout, message: function);
      }
      if (code == FbpErrorCode.deviceIsDisconnected.index ||
          code == FbpErrorCode.connectionCanceled.index) {
        return GattException(GattFailure.disconnected, message: function);
      }
      if (code == FbpErrorCode.adapterIsOff.index) {
        return GattException(GattFailure.bluetoothOff, message: function);
      }
      if (code == FbpErrorCode.serviceNotFound.index ||
          code == FbpErrorCode.characteristicNotFound.index) {
        return GattException(GattFailure.missing, message: function);
      }
    } else if (function == 'readCharacteristic' ||
        function == 'writeCharacteristic' ||
        function == 'setNotifyValue') {
      return GattException(
        GattFailure.att,
        code: error.code,
        message: function,
      );
    }
    final text = (error.description ?? '').toLowerCase();
    if (text.contains('permission')) {
      return GattException(GattFailure.permissionDenied, message: function);
    }
    return GattException(
      GattFailure.other,
      code: error.code,
      message: function,
    );
  }
  if (error is PlatformException) {
    final text = '${error.code} ${error.message ?? ''}'.toLowerCase();
    if (text.contains('permission')) {
      return const GattException(GattFailure.permissionDenied);
    }
    if (text.contains('turned on') || text.contains('adapter is off')) {
      return const GattException(GattFailure.bluetoothOff);
    }
    if (text.contains('not connected') || text.contains('disconnected')) {
      return const GattException(GattFailure.disconnected);
    }
    return GattException(GattFailure.other, message: error.code);
  }
  if (error is TimeoutException) {
    return const GattException(GattFailure.timeout);
  }
  return const GattException(GattFailure.other);
}

Future<T> _fbp<T>(Future<T> Function() call) async {
  try {
    return await call();
  } catch (e) {
    throw gattExceptionFor(e);
  }
}

class _FbpGattPlatform implements GattPlatform {
  const _FbpGattPlatform();

  /// Requested on Android so a 512-byte command fits in one write.
  static const _mtu = 517;

  @override
  Future<GattSession> connect(String bleId, {required Duration timeout}) async {
    if (!await FlutterBluePlus.isSupported) {
      throw const GattException(GattFailure.other, message: 'unsupported');
    }
    final adapter = await FlutterBluePlus.adapterState
        .firstWhere(
          (s) =>
              s != BluetoothAdapterState.unknown &&
              s != BluetoothAdapterState.turningOn,
        )
        .timeout(
          const Duration(seconds: 3),
          onTimeout: () => FlutterBluePlus.adapterStateNow,
        );
    // Shared with PresenceScanner so adapter states map identically.
    switch (failureForAdapterState(adapter)) {
      case null:
        break;
      case PresenceFailureReason.bluetoothOff:
        throw const GattException(GattFailure.bluetoothOff);
      case PresenceFailureReason.permissionDenied:
        throw const GattException(GattFailure.permissionDenied);
      case PresenceFailureReason.unsupported:
      case PresenceFailureReason.locationOff:
      case PresenceFailureReason.unknown:
        throw const GattException(GattFailure.other, message: 'adapter');
    }

    final device = BluetoothDevice.fromId(bleId);
    try {
      // mtu: null, so a failed MTU request doesn't fail the connect.
      await _fbp(
        () => device.connect(
          license: License.nonprofit,
          timeout: timeout,
          mtu: null,
        ),
      );
      if (!kIsWeb && Platform.isAndroid) {
        try {
          await device.requestMtu(_mtu);
        } catch (_) {
          debugPrint('PiLink: requestMtu failed, using long writes');
        }
      }
      final services = await _fbp(() => device.discoverServices());
      final serviceGuid = Guid(rpiNetmgrServiceUuid);
      final service = services.where((s) => s.uuid == serviceGuid).firstOrNull;
      if (service == null) {
        throw const GattException(GattFailure.missing, message: 'service');
      }
      final chars = <PiCharacteristic, BluetoothCharacteristic>{};
      for (final c in PiCharacteristic.values) {
        final guid = Guid(c.uuid);
        final found = service.characteristics
            .where((ch) => ch.uuid == guid)
            .firstOrNull;
        if (found == null) {
          throw GattException(GattFailure.missing, message: c.name);
        }
        chars[c] = found;
      }
      return _FbpGattSession(device, chars);
    } catch (e) {
      try {
        await device.disconnect();
      } catch (_) {}
      throw gattExceptionFor(e);
    }
  }
}

class _FbpGattSession implements GattSession {
  _FbpGattSession(this._device, this._chars);

  final BluetoothDevice _device;
  final Map<PiCharacteristic, BluetoothCharacteristic> _chars;

  @override
  Stream<bool> get connectionState => _device.connectionState.map(
    (s) => s == BluetoothConnectionState.connected,
  );

  @override
  Future<List<int>> read(PiCharacteristic c) => _fbp(() => _chars[c]!.read());

  @override
  Future<void> write(PiCharacteristic c, List<int> value) =>
      _fbp(() => _chars[c]!.write(value, allowLongWrite: true));

  @override
  Stream<List<int>> notifications(PiCharacteristic c) =>
      _chars[c]!.onValueReceived;

  @override
  Future<void> setNotify(PiCharacteristic c, bool enabled) =>
      _fbp(() => _chars[c]!.setNotifyValue(enabled));

  @override
  Future<void> disconnect() => _fbp(() => _device.disconnect());
}
