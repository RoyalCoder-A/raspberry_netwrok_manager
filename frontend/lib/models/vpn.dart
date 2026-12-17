import 'package:flutter/foundation.dart';

// Typed models for the Pi's OpenVPN API (`/api/v1/vpn`, HTTP only).
//
// All `fromJson` factories are strict: a wrong type throws a
// [FormatException]. Nullable fields accept a missing key or `null`.
// Passwords only ever travel from the app to the Pi: no response model has
// one, and request models redact them in `toString`.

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

bool _bool(Map<Object?, Object?> json, String key, String what) {
  final v = json[key];
  if (v is! bool) {
    throw FormatException('$what JSON "$key" must be a boolean', json);
  }
  return v;
}

List<Object?> _list(Map<Object?, Object?> json, String key, String what) {
  final v = json[key];
  if (v is! List) {
    throw FormatException('$what JSON "$key" must be a list', json);
  }
  return v;
}

/// Live state of one tunnel.
enum VpnState {
  disconnected,
  connecting,
  connected,
  failed;

  /// Unknown values map to [disconnected] (forward compatible).
  static VpnState parse(String value) => switch (value) {
    'connecting' => connecting,
    'connected' => connected,
    'failed' => failed,
    _ => disconnected,
  };
}

/// The HTTP proxy a config reaches its VPN server through (no password).
@immutable
class VpnProxy {
  const VpnProxy({required this.host, required this.port, this.username});

  factory VpnProxy.fromJson(Object? json) {
    const w = 'VpnProxy';
    final m = _map(json, w);
    final port = _int(m, 'port', w);
    if (port < 1 || port > 65535) {
      throw FormatException('$w JSON "port" must be a port (1-65535)', json);
    }
    return VpnProxy(
      host: _string(m, 'host', w),
      port: port,
      username: _optString(m, 'username', w),
    );
  }

  final String host;
  final int port;

  /// Basic auth username, or null without auth.
  final String? username;

  @override
  bool operator ==(Object other) =>
      other is VpnProxy &&
      other.host == host &&
      other.port == port &&
      other.username == username;

  @override
  int get hashCode => Object.hash(host, port, username);

  @override
  String toString() => 'VpnProxy($host:$port, auth: ${username != null})';
}

/// One stored OpenVPN config and its live state.
@immutable
class VpnConfig {
  const VpnConfig({
    required this.id,
    required this.name,
    required this.device,
    required this.state,
    required this.ipv4,
    required this.autoconnect,
    required this.username,
    required this.proxy,
  });

  factory VpnConfig.fromJson(Object? json) {
    const w = 'VpnConfig';
    final m = _map(json, w);
    final proxy = m['proxy'];
    final ipv4 = _optString(m, 'ipv4', w);
    return VpnConfig(
      id: _int(m, 'id', w),
      name: _string(m, 'name', w),
      device: _string(m, 'device', w),
      state: VpnState.parse(_string(m, 'state', w)),
      ipv4: (ipv4 == null || ipv4.isEmpty) ? null : ipv4,
      autoconnect: _bool(m, 'autoconnect', w),
      username: _optString(m, 'username', w),
      proxy: proxy == null ? null : VpnProxy.fromJson(proxy),
    );
  }

  /// `{"config": VpnConfig}` (PATCH, connect, disconnect).
  factory VpnConfig.fromWrappedJson(Object? json) {
    const w = 'VpnConfigResponse';
    final m = _map(json, w);
    if (!m.containsKey('config')) {
      throw FormatException('$w JSON must contain "config"', json);
    }
    return VpnConfig.fromJson(m['config']);
  }

  final int id;
  final String name;

  /// Tunnel device on the Pi, e.g. `rvpn3`.
  final String device;
  final VpnState state;

  /// Tunnel IPv4, or null.
  final String? ipv4;

  /// Desired state: connected (kept up across reboots) or not.
  final bool autoconnect;

  /// VPN username when the config uses stored credentials, else null.
  final String? username;
  final VpnProxy? proxy;

  bool get isConnecting => state == VpnState.connecting;

  @override
  bool operator ==(Object other) =>
      other is VpnConfig &&
      other.id == id &&
      other.name == name &&
      other.device == device &&
      other.state == state &&
      other.ipv4 == ipv4 &&
      other.autoconnect == autoconnect &&
      other.username == username &&
      other.proxy == proxy;

  @override
  int get hashCode =>
      Object.hash(id, name, device, state, ipv4, autoconnect, username, proxy);

  @override
  String toString() =>
      'VpnConfig($id, $name, $device, ${state.name}, ipv4: $ipv4, '
      'autoconnect: $autoconnect, proxy: $proxy)';
}

/// Response of `GET /api/v1/vpn`.
@immutable
class VpnList {
  const VpnList({required this.openvpnInstalled, required this.configs});

  factory VpnList.fromJson(Object? json) {
    const w = 'VpnList';
    final m = _map(json, w);
    return VpnList(
      openvpnInstalled: _bool(m, 'openvpn_installed', w),
      configs: List.unmodifiable(
        _list(m, 'configs', w).map(VpnConfig.fromJson),
      ),
    );
  }

  /// Whether `/usr/sbin/openvpn` exists on the Pi.
  final bool openvpnInstalled;
  final List<VpnConfig> configs;

  @override
  String toString() =>
      'VpnList(openvpn: $openvpnInstalled, configs: ${configs.length})';
}

/// Response of `POST /api/v1/vpn`: the new config and the directives the Pi
/// dropped from the upload.
@immutable
class VpnCreated {
  const VpnCreated({required this.config, required this.ignored});

  factory VpnCreated.fromJson(Object? json) {
    const w = 'VpnCreated';
    final m = _map(json, w);
    final ignored = <String>[];
    for (final v in _list(m, 'ignored', w)) {
      if (v is! String) {
        throw FormatException('$w JSON "ignored" must hold strings', json);
      }
      ignored.add(v);
    }
    return VpnCreated(
      config: VpnConfig.fromJson(m['config']),
      ignored: List.unmodifiable(ignored),
    );
  }

  final VpnConfig config;
  final List<String> ignored;
}

/// Username and password for `auth-user-pass` configs. The password is
/// never printed.
@immutable
class VpnCredentials {
  const VpnCredentials({required this.username, required this.password});

  final String username;
  final String password;

  Map<String, Object?> toJson() => {'username': username, 'password': password};

  @override
  String toString() => 'VpnCredentials($username, password: <redacted>)';
}

/// HTTP proxy settings sent to the Pi. [username] and [password] are both
/// set (Basic auth) or both null. The password is never printed.
@immutable
class VpnProxySettings {
  const VpnProxySettings({
    required this.host,
    required this.port,
    this.username,
    this.password,
  });

  final String host;
  final int port;
  final String? username;
  final String? password;

  Map<String, Object?> toJson() => {
    'host': host,
    'port': port,
    if (username != null) 'username': username,
    if (password != null) 'password': password,
  };

  @override
  String toString() =>
      'VpnProxySettings($host:$port, auth: ${username != null})';
}

/// Body of `POST /api/v1/vpn`. Never printed with secrets.
@immutable
class VpnCreate {
  const VpnCreate({
    required this.name,
    required this.config,
    this.credentials,
    this.proxy,
  });

  final String name;

  /// The `.ovpn` text.
  final String config;
  final VpnCredentials? credentials;
  final VpnProxySettings? proxy;

  Map<String, Object?> toJson() => {
    'name': name,
    'config': config,
    if (credentials != null) 'username': credentials!.username,
    if (credentials != null) 'password': credentials!.password,
    if (proxy != null) 'proxy': proxy!.toJson(),
  };

  @override
  String toString() =>
      'VpnCreate($name, ${config.length} chars, credentials: '
      '${credentials != null}, proxy: $proxy)';
}

/// Body of `PATCH /api/v1/vpn/{id}`. A field that isn't set is omitted
/// (unchanged); set to null it is sent as `null` (removed).
@immutable
class VpnUpdate {
  const VpnUpdate({
    this.name,
    this.setCredentials = false,
    this.credentials,
    this.setProxy = false,
    this.proxy,
  });

  /// New name, or null to keep it.
  final String? name;

  /// Send [credentials] (null removes them).
  final bool setCredentials;
  final VpnCredentials? credentials;

  /// Send [proxy] (null removes it). Replaces the old proxy completely.
  final bool setProxy;
  final VpnProxySettings? proxy;

  bool get isEmpty => name == null && !setCredentials && !setProxy;

  Map<String, Object?> toJson() => {
    if (name != null) 'name': name,
    if (setCredentials) 'credentials': credentials?.toJson(),
    if (setProxy) 'proxy': proxy?.toJson(),
  };

  @override
  String toString() =>
      'VpnUpdate(name: $name, credentials: '
      '${setCredentials ? (credentials == null ? 'remove' : 'set') : '-'}, '
      'proxy: ${setProxy ? (proxy ?? 'remove') : '-'})';
}
