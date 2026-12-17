import 'package:flutter/foundation.dart';

// Typed models for the Pi's hotspot API (`/api/v1/hotspot`, HTTP only).
//
// All `fromJson` factories are strict: a wrong type throws a
// [FormatException]. Nullable fields accept a missing key or `null`.
// The hotspot password is returned to the authenticated owner (shown and
// shared like on a router admin page) but never printed by `toString`.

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
  final s = v as String?;
  return (s == null || s.isEmpty) ? null : s;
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

/// Wi-Fi band of a hotspot. JSON `"2.4"` / `"5"`.
enum HotspotBand {
  ghz2_4('2.4', '2.4 GHz'),
  ghz5('5', '5 GHz');

  const HotspotBand(this.json, this.label);

  final String json;
  final String label;

  static HotspotBand parse(String value) => switch (value) {
    '2.4' => ghz2_4,
    '5' => ghz5,
    _ => throw FormatException('unknown hotspot band', value),
  };
}

/// Live state of a hotspot.
enum HotspotState {
  off,
  starting,
  on,

  /// Enabled, but neither active nor activating.
  failed;

  /// Unknown values map to [off] (forward compatible).
  static HotspotState parse(String value) => switch (value) {
    'starting' => starting,
    'on' => on,
    'failed' => failed,
    _ => off,
  };
}

/// The hotspot configured on one interface and its live state.
@immutable
class Hotspot {
  const Hotspot({
    required this.interface,
    required this.ssid,
    required this.password,
    required this.band,
    required this.hidden,
    required this.enabled,
    required this.state,
    required this.error,
    required this.gateway,
    required this.subnet,
    required this.clientsConnected,
  });

  factory Hotspot.fromJson(Object? json) {
    const w = 'Hotspot';
    final m = _map(json, w);
    final clients = _int(m, 'clients_connected', w);
    if (clients < 0) {
      throw FormatException('$w JSON "clients_connected" must be >= 0', json);
    }
    return Hotspot(
      interface: _string(m, 'interface', w),
      ssid: _string(m, 'ssid', w),
      password: _string(m, 'password', w),
      band: HotspotBand.parse(_string(m, 'band', w)),
      hidden: _bool(m, 'hidden', w),
      enabled: _bool(m, 'enabled', w),
      state: HotspotState.parse(_string(m, 'state', w)),
      error: _optString(m, 'error', w),
      gateway: _string(m, 'gateway', w),
      subnet: _string(m, 'subnet', w),
      clientsConnected: clients,
    );
  }

  /// `{"hotspot": Hotspot}` (PUT, enable, disable).
  factory Hotspot.fromWrappedJson(Object? json) {
    const w = 'HotspotResponse';
    final m = _map(json, w);
    if (!m.containsKey('hotspot')) {
      throw FormatException('$w JSON must contain "hotspot"', json);
    }
    return Hotspot.fromJson(m['hotspot']);
  }

  /// Interface name on the Pi, e.g. `wlan1`.
  final String interface;
  final String ssid;

  /// WPA2 passphrase. Never printed.
  final String password;
  final HotspotBand band;
  final bool hidden;

  /// Desired state: on (kept on across reboots) or off.
  final bool enabled;
  final HotspotState state;

  /// Last activation error, or null.
  final String? error;

  /// The Pi's address on the hotspot subnet, e.g. `10.42.1.1`.
  final String gateway;

  /// e.g. `10.42.1.0/24`.
  final String subnet;
  final int clientsConnected;

  bool get isStarting => state == HotspotState.starting;

  @override
  bool operator ==(Object other) =>
      other is Hotspot &&
      other.interface == interface &&
      other.ssid == ssid &&
      other.password == password &&
      other.band == band &&
      other.hidden == hidden &&
      other.enabled == enabled &&
      other.state == state &&
      other.error == error &&
      other.gateway == gateway &&
      other.subnet == subnet &&
      other.clientsConnected == clientsConnected;

  @override
  int get hashCode => Object.hash(
    interface,
    ssid,
    password,
    band,
    hidden,
    enabled,
    state,
    error,
    gateway,
    subnet,
    clientsConnected,
  );

  @override
  String toString() =>
      'Hotspot($interface, $ssid, password: <redacted>, ${band.json} GHz, '
      'hidden: $hidden, enabled: $enabled, ${state.name}, $subnet, '
      'clients: $clientsConnected)';
}

/// Response of `GET /api/v1/hotspot`.
@immutable
class HotspotList {
  const HotspotList({required this.firewallAvailable, required this.hotspots});

  factory HotspotList.fromJson(Object? json) {
    const w = 'HotspotList';
    final m = _map(json, w);
    return HotspotList(
      firewallAvailable: _bool(m, 'firewall_available', w),
      hotspots: List.unmodifiable(
        _list(m, 'hotspots', w).map(Hotspot.fromJson),
      ),
    );
  }

  /// Whether nftables (`/usr/sbin/nft`) is installed on the Pi. Without it
  /// a hotspot can't be turned on.
  final bool firewallAvailable;

  /// Configured interfaces only.
  final List<Hotspot> hotspots;

  /// The hotspot configured on [iface], or null.
  Hotspot? of(String iface) {
    for (final h in hotspots) {
      if (h.interface == iface) return h;
    }
    return null;
  }

  @override
  String toString() =>
      'HotspotList(firewall: $firewallAvailable, hotspots: $hotspots)';
}

/// One device on a hotspot: connected, holding a DHCP lease or blocked.
@immutable
class HotspotClient {
  const HotspotClient({
    required this.mac,
    required this.ip,
    required this.hostname,
    required this.connected,
    required this.blocked,
  });

  factory HotspotClient.fromJson(Object? json) {
    const w = 'HotspotClient';
    final m = _map(json, w);
    return HotspotClient(
      mac: _string(m, 'mac', w),
      ip: _optString(m, 'ip', w),
      hostname: _optString(m, 'hostname', w),
      connected: _bool(m, 'connected', w),
      blocked: _bool(m, 'blocked', w),
    );
  }

  /// `{"clients": [Client]}`.
  static List<HotspotClient> listFromJson(Object? json) {
    const w = 'HotspotClients';
    final m = _map(json, w);
    return List.unmodifiable(
      _list(m, 'clients', w).map(HotspotClient.fromJson),
    );
  }

  /// Lowercase, colon-separated, e.g. `aa:bb:cc:dd:ee:ff`.
  final String mac;
  final String? ip;
  final String? hostname;
  final bool connected;
  final bool blocked;

  @override
  bool operator ==(Object other) =>
      other is HotspotClient &&
      other.mac == mac &&
      other.ip == ip &&
      other.hostname == hostname &&
      other.connected == connected &&
      other.blocked == blocked;

  @override
  int get hashCode => Object.hash(mac, ip, hostname, connected, blocked);

  @override
  String toString() =>
      'HotspotClient($mac, $ip, $hostname, connected: $connected, '
      'blocked: $blocked)';
}

/// Body of `PUT /api/v1/hotspot/{iface}`. The password is never printed.
@immutable
class HotspotSettings {
  const HotspotSettings({
    required this.ssid,
    required this.password,
    required this.band,
    required this.hidden,
  });

  final String ssid;
  final String password;
  final HotspotBand band;
  final bool hidden;

  Map<String, Object?> toJson() => {
    'ssid': ssid,
    'password': password,
    'band': band.json,
    'hidden': hidden,
  };

  @override
  String toString() =>
      'HotspotSettings($ssid, password: <redacted>, ${band.json} GHz, '
      'hidden: $hidden)';
}
