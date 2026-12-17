import 'dart:convert';

import 'package:flutter/foundation.dart';

// Typed models for the Pi's network API (HTTP `/api/v1` and the BLE
// characteristics, which share the same JSON shapes).
//
// All `fromJson` factories are strict: a wrong type throws a
// [FormatException]. Nullable fields accept a missing key or `null`.

Map<Object?, Object?> _map(Object? json, String what) {
  if (json is! Map) throw FormatException('$what JSON must be an object', json);
  return json;
}

String _string(Map<Object?, Object?> json, String key, String what) {
  final v = json[key];
  if (v is! String) {
    throw FormatException('$what JSON "$key" must be a string', json);
  }
  return v;
}

String? _optString(Map<Object?, Object?> json, String key, String what) {
  final v = json[key];
  if (v != null && v is! String) {
    throw FormatException('$what JSON "$key" must be a string or null', json);
  }
  return v as String?;
}

int _int(Map<Object?, Object?> json, String key, String what) {
  final v = json[key];
  if (v is! int) {
    throw FormatException('$what JSON "$key" must be an integer', json);
  }
  return v;
}

int? _optInt(Map<Object?, Object?> json, String key, String what) {
  final v = json[key];
  if (v != null && v is! int) {
    throw FormatException('$what JSON "$key" must be an integer or null', json);
  }
  return v as int?;
}

bool _bool(Map<Object?, Object?> json, String key, String what) {
  final v = json[key];
  if (v is! bool) {
    throw FormatException('$what JSON "$key" must be a boolean', json);
  }
  return v;
}

int _port(Map<Object?, Object?> json, String key, String what) {
  final v = _int(json, key, what);
  if (v < 1 || v > 65535) {
    throw FormatException('$what JSON "$key" must be a port (1-65535)', json);
  }
  return v;
}

T _enum<T extends Enum>(
  Map<Object?, Object?> json,
  String key,
  String what,
  Map<String, T> values,
) {
  final v = _string(json, key, what);
  final e = values[v];
  if (e == null) {
    throw FormatException('$what JSON "$key" has unknown value "$v"', json);
  }
  return e;
}

List<Object?> _list(Map<Object?, Object?> json, String key, String what) {
  final v = json[key];
  if (v is! List) {
    throw FormatException('$what JSON "$key" must be a list', json);
  }
  return v;
}

/// Response of `GET /api/v1/health` (no auth).
@immutable
class ServiceHealth {
  const ServiceHealth({required this.name, required this.version});

  factory ServiceHealth.fromJson(Object? json) {
    final m = _map(json, 'Health');
    return ServiceHealth(
      name: _string(m, 'name', 'Health'),
      version: _string(m, 'version', 'Health'),
    );
  }

  final String name;
  final String version;

  @override
  bool operator ==(Object other) =>
      other is ServiceHealth && other.name == name && other.version == version;

  @override
  int get hashCode => Object.hash(name, version);

  @override
  String toString() => 'ServiceHealth(name: $name, version: $version)';
}

/// The BLE Info characteristic: `{"ip": "..."|null, "port": N, "version": ".."}`.
///
/// [ip] is null when the Pi has no network address.
@immutable
class PiInfo {
  const PiInfo({required this.ip, required this.port, required this.version});

  factory PiInfo.fromJson(Object? json) {
    const w = 'PiInfo';
    final m = _map(json, w);
    final ip = _optString(m, 'ip', w);
    return PiInfo(
      ip: (ip == null || ip.isEmpty) ? null : ip,
      port: _port(m, 'port', w),
      version: _string(m, 'version', w),
    );
  }

  /// Parses the raw UTF-8 bytes of the BLE Info characteristic.
  ///
  /// Throws a [FormatException] on invalid UTF-8, JSON or shape.
  factory PiInfo.fromBytes(List<int> bytes) =>
      PiInfo.fromJson(jsonDecode(utf8.decode(bytes)));

  final String? ip;
  final int port;
  final String version;

  @override
  bool operator ==(Object other) =>
      other is PiInfo &&
      other.ip == ip &&
      other.port == port &&
      other.version == version;

  @override
  int get hashCode => Object.hash(ip, port, version);

  @override
  String toString() => 'PiInfo(ip: $ip, port: $port, version: $version)';
}

enum InterfaceKind { wifi, ethernet }

enum InterfaceState { connected, connecting, disconnected, unavailable }

enum WifiOperationState { connecting, succeeded, failed }

enum WifiConnectError { wrongPassword, notFound, timeout, failed }

const _kinds = {'wifi': InterfaceKind.wifi, 'ethernet': InterfaceKind.ethernet};

const _states = {
  'connected': InterfaceState.connected,
  'connecting': InterfaceState.connecting,
  'disconnected': InterfaceState.disconnected,
  'unavailable': InterfaceState.unavailable,
};

const _opStates = {
  'connecting': WifiOperationState.connecting,
  'succeeded': WifiOperationState.succeeded,
  'failed': WifiOperationState.failed,
};

const _opErrors = {
  'wrong_password': WifiConnectError.wrongPassword,
  'not_found': WifiConnectError.notFound,
  'timeout': WifiConnectError.timeout,
  'failed': WifiConnectError.failed,
};

/// The latest connect operation on one Wi-Fi interface.
@immutable
class WifiOperation {
  const WifiOperation({
    required this.state,
    required this.ssid,
    this.error,
    this.reverted = false,
  });

  factory WifiOperation.fromJson(Object? json) {
    const w = 'WifiOperation';
    final m = _map(json, w);
    final rawError = m['error'];
    return WifiOperation(
      state: _enum(m, 'state', w, _opStates),
      ssid: _string(m, 'ssid', w),
      error: rawError == null ? null : _enum(m, 'error', w, _opErrors),
      reverted: _bool(m, 'reverted', w),
    );
  }

  final WifiOperationState state;
  final String ssid;

  /// Set when [state] is [WifiOperationState.failed].
  final WifiConnectError? error;

  /// Whether the Pi re-activated the previous connection after a failure.
  final bool reverted;

  bool get isConnecting => state == WifiOperationState.connecting;

  @override
  bool operator ==(Object other) =>
      other is WifiOperation &&
      other.state == state &&
      other.ssid == ssid &&
      other.error == error &&
      other.reverted == reverted;

  @override
  int get hashCode => Object.hash(state, ssid, error, reverted);

  @override
  String toString() =>
      'WifiOperation(state: ${state.name}, ssid: $ssid, '
      'error: ${error?.name}, reverted: $reverted)';
}

/// One network interface on the Pi.
@immutable
class NetInterface {
  const NetInterface({
    required this.name,
    required this.kind,
    required this.state,
    this.ssid,
    this.signal,
    this.ipv4,
    this.operation,
    this.free = false,
  });

  factory NetInterface.fromJson(Object? json) {
    const w = 'NetInterface';
    final m = _map(json, w);
    final op = m['operation'];
    return NetInterface(
      name: _string(m, 'name', w),
      kind: _enum(m, 'kind', w, _kinds),
      state: _enum(m, 'state', w, _states),
      ssid: _optString(m, 'ssid', w),
      signal: _optInt(m, 'signal', w),
      ipv4: _optString(m, 'ipv4', w),
      operation: op == null ? null : WifiOperation.fromJson(op),
      // Older backends don't send "free": missing (or null) means false.
      free: m['free'] == null ? false : _bool(m, 'free', w),
    );
  }

  /// Parses `{"interface": {...}}`, the response of
  /// `POST /wifi/{iface}/free|unfree` and the `data` of the BLE `free` and
  /// `unfree` results.
  factory NetInterface.fromWrappedJson(Object? json) {
    const w = 'InterfaceResponse';
    final m = _map(json, w);
    if (!m.containsKey('interface')) {
      throw FormatException('$w JSON must contain "interface"', json);
    }
    return NetInterface.fromJson(m['interface']);
  }

  final String name;
  final InterfaceKind kind;
  final InterfaceState state;
  final String? ssid;

  /// Signal strength 0–100, Wi-Fi only.
  final int? signal;
  final String? ipv4;
  final WifiOperation? operation;

  /// Whether the interface is freed (disconnected, autoconnect blocked and
  /// reserved for later use). Always false from backends without the feature.
  final bool free;

  bool get isConnected => state == InterfaceState.connected;

  @override
  bool operator ==(Object other) =>
      other is NetInterface &&
      other.name == name &&
      other.kind == kind &&
      other.state == state &&
      other.ssid == ssid &&
      other.signal == signal &&
      other.ipv4 == ipv4 &&
      other.operation == operation &&
      other.free == free;

  @override
  int get hashCode =>
      Object.hash(name, kind, state, ssid, signal, ipv4, operation, free);

  @override
  String toString() =>
      'NetInterface(name: $name, kind: ${kind.name}, state: ${state.name}, '
      'ssid: $ssid, signal: $signal, ipv4: $ipv4, operation: $operation, '
      'free: $free)';
}

/// Response of `GET /api/v1/network`.
@immutable
class NetworkStatus {
  const NetworkStatus({
    required this.hostname,
    required this.version,
    required this.primaryIp,
    required this.port,
    required this.interfaces,
  });

  factory NetworkStatus.fromJson(Object? json) {
    const w = 'NetworkStatus';
    final m = _map(json, w);
    return NetworkStatus(
      hostname: _string(m, 'hostname', w),
      version: _string(m, 'version', w),
      primaryIp: _optString(m, 'primary_ip', w),
      port: _port(m, 'port', w),
      interfaces: List.unmodifiable(
        _list(m, 'interfaces', w).map(NetInterface.fromJson),
      ),
    );
  }

  final String hostname;
  final String version;
  final String? primaryIp;
  final int port;
  final List<NetInterface> interfaces;

  List<NetInterface> get wifiInterfaces =>
      interfaces.where((i) => i.kind == InterfaceKind.wifi).toList();

  List<NetInterface> get ethernetInterfaces =>
      interfaces.where((i) => i.kind == InterfaceKind.ethernet).toList();

  /// The interface named [name], or null.
  NetInterface? interface(String name) {
    for (final i in interfaces) {
      if (i.name == name) return i;
    }
    return null;
  }

  @override
  bool operator ==(Object other) =>
      other is NetworkStatus &&
      other.hostname == hostname &&
      other.version == version &&
      other.primaryIp == primaryIp &&
      other.port == port &&
      listEquals(other.interfaces, interfaces);

  @override
  int get hashCode => Object.hash(
    hostname,
    version,
    primaryIp,
    port,
    Object.hashAll(interfaces),
  );

  @override
  String toString() =>
      'NetworkStatus(hostname: $hostname, version: $version, '
      'primaryIp: $primaryIp, port: $port, interfaces: $interfaces)';
}

/// One entry of a Wi-Fi scan.
@immutable
class WifiNetwork {
  const WifiNetwork({
    required this.ssid,
    required this.signal,
    required this.secure,
    required this.inUse,
  });

  factory WifiNetwork.fromJson(Object? json) {
    const w = 'WifiNetwork';
    final m = _map(json, w);
    return WifiNetwork(
      ssid: _string(m, 'ssid', w),
      signal: _int(m, 'signal', w),
      secure: _bool(m, 'secure', w),
      inUse: _bool(m, 'in_use', w),
    );
  }

  /// Parses `{"networks": [...]}` (`GET /wifi/{iface}/networks`).
  static List<WifiNetwork> listFromJson(Object? json) {
    const w = 'WifiNetworks';
    final m = _map(json, w);
    return List.unmodifiable(_list(m, 'networks', w).map(WifiNetwork.fromJson));
  }

  final String ssid;
  final int signal;
  final bool secure;
  final bool inUse;

  @override
  bool operator ==(Object other) =>
      other is WifiNetwork &&
      other.ssid == ssid &&
      other.signal == signal &&
      other.secure == secure &&
      other.inUse == inUse;

  @override
  int get hashCode => Object.hash(ssid, signal, secure, inUse);

  @override
  String toString() =>
      'WifiNetwork(ssid: $ssid, signal: $signal, secure: $secure, '
      'inUse: $inUse)';
}

// ---------------------------------------------------------------------------
// Client-side validation, matching the backend rules in `core/wifi.rs`.
// Each returns null when valid, or a short user-facing error message.
// ---------------------------------------------------------------------------

final _hex64 = RegExp(r'^[0-9a-fA-F]{64}$');

/// Wi-Fi password.
///
/// `null` or empty means an open network and is valid unless [required] is
/// true (secure networks). Otherwise: 8–63 printable ASCII characters, or
/// exactly 64 hex characters.
String? validateWifiPassword(String? password, {bool required = false}) {
  if (password == null || password.isEmpty) {
    return required ? 'Enter the password.' : null;
  }
  if (_hex64.hasMatch(password)) return null;
  if (password.codeUnits.any((c) => c < 0x20 || c > 0x7E)) {
    return 'Password may only contain printable ASCII characters.';
  }
  if (password.length < 8) return 'Password must be at least 8 characters.';
  if (password.length > 63) return 'Password must be at most 63 characters.';
  return null;
}
