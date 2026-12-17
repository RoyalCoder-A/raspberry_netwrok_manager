import 'package:flutter/foundation.dart';

// Typed models for the Pi's policy routes API (`/api/v1/routes`, HTTP only).
//
// All `fromJson` factories are strict: a wrong type or an unknown source /
// destination / via `type` throws a [FormatException]. Nullable fields
// accept a missing key or `null`.
//
// The route class is named [PolicyRoute] (not `Route`) so it doesn't clash
// with Flutter's navigator `Route`.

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

/// Maximum number of routes the Pi stores.
const int maxRoutes = 32;

/// Maximum number of sources, and of destinations, per route.
const int maxRouteEntries = 8;

/// Live status of one route on the Pi.
enum RouteStatus {
  /// Rules are loaded and the target is up.
  active,

  /// Switched off.
  disabled,

  /// The target is down, or no source / destination is resolvable yet.
  waiting,

  /// The VPN or hotspot is missing, or loading the rules failed.
  error;

  /// Unknown values map to [waiting] (forward compatible).
  static RouteStatus parse(String value) => switch (value) {
    'active' => active,
    'disabled' => disabled,
    'error' => error,
    _ => waiting,
  };
}

// ---------------------------------------------------------------------------
// Sources

/// Where a route's traffic comes from.
@immutable
sealed class RouteSource {
  const RouteSource();

  factory RouteSource.fromJson(Object? json) {
    const w = 'RouteSource';
    final m = _map(json, w);
    return switch (_string(m, 'type', w)) {
      'this_pi' => const ThisPiSource(),
      'all_hotspots' => const AllHotspotsSource(),
      'hotspot' => HotspotSource(_string(m, 'iface', w)),
      'local_network' => LocalNetworkSource(_string(m, 'iface', w)),
      'cidr' => CidrSource(_string(m, 'cidr', w)),
      final t => throw FormatException('$w JSON has unknown type "$t"', json),
    };
  }

  Map<String, Object?> toJson();

  /// e.g. "This Pi", "Hotspot wlan1", "Local network wlan0", "10.0.0.0/8".
  String get label;
}

/// Traffic the Pi itself creates. Can't be mixed with other sources.
final class ThisPiSource extends RouteSource {
  const ThisPiSource();

  @override
  Map<String, Object?> toJson() => {'type': 'this_pi'};

  @override
  String get label => 'This Pi';

  @override
  bool operator ==(Object other) => other is ThisPiSource;

  @override
  int get hashCode => (ThisPiSource).hashCode;

  @override
  String toString() => 'ThisPiSource()';
}

/// Clients of every enabled hotspot.
final class AllHotspotsSource extends RouteSource {
  const AllHotspotsSource();

  @override
  Map<String, Object?> toJson() => {'type': 'all_hotspots'};

  @override
  String get label => 'All hotspots';

  @override
  bool operator ==(Object other) => other is AllHotspotsSource;

  @override
  int get hashCode => (AllHotspotsSource).hashCode;

  @override
  String toString() => 'AllHotspotsSource()';
}

/// Clients of the hotspot on [iface].
final class HotspotSource extends RouteSource {
  const HotspotSource(this.iface);

  final String iface;

  @override
  Map<String, Object?> toJson() => {'type': 'hotspot', 'iface': iface};

  @override
  String get label => 'Hotspot $iface';

  @override
  bool operator ==(Object other) =>
      other is HotspotSource && other.iface == iface;

  @override
  int get hashCode => Object.hash('hotspot', iface);

  @override
  String toString() => 'HotspotSource($iface)';
}

/// Devices on [iface]'s subnet that use the Pi as their gateway.
final class LocalNetworkSource extends RouteSource {
  const LocalNetworkSource(this.iface);

  final String iface;

  @override
  Map<String, Object?> toJson() => {'type': 'local_network', 'iface': iface};

  @override
  String get label => 'Local network $iface';

  @override
  bool operator ==(Object other) =>
      other is LocalNetworkSource && other.iface == iface;

  @override
  int get hashCode => Object.hash('local_network', iface);

  @override
  String toString() => 'LocalNetworkSource($iface)';
}

/// A custom IPv4 address or CIDR, e.g. `192.168.1.0/24`.
final class CidrSource extends RouteSource {
  const CidrSource(this.cidr);

  final String cidr;

  @override
  Map<String, Object?> toJson() => {'type': 'cidr', 'cidr': cidr};

  @override
  String get label => cidr;

  @override
  bool operator ==(Object other) => other is CidrSource && other.cidr == cidr;

  @override
  int get hashCode => Object.hash('cidr', cidr);

  @override
  String toString() => 'CidrSource($cidr)';
}

// ---------------------------------------------------------------------------
// Destinations

/// Where a route's traffic goes to.
@immutable
sealed class RouteDestination {
  const RouteDestination();

  factory RouteDestination.fromJson(Object? json) {
    const w = 'RouteDestination';
    final m = _map(json, w);
    return switch (_string(m, 'type', w)) {
      'internet' => const InternetDestination(),
      // No hotspot destination: NetworkManager's hotspot firewall rejects
      // new flows into a hotspot, so the Pi refuses (and never stores) it.
      // `{"type":"hotspot"}` lands in the unknown-type error below.
      'local_network' => LocalNetworkDestination(_string(m, 'iface', w)),
      'cidr' => CidrDestination(_string(m, 'cidr', w)),
      final t => throw FormatException('$w JSON has unknown type "$t"', json),
    };
  }

  Map<String, Object?> toJson();

  /// e.g. "Internet", "Local network eth0", "8.8.8.8/32".
  String get label;
}

/// Any IPv4 address except the Pi's own connected subnets and 127/8.
final class InternetDestination extends RouteDestination {
  const InternetDestination();

  @override
  Map<String, Object?> toJson() => {'type': 'internet'};

  @override
  String get label => 'Internet';

  @override
  bool operator ==(Object other) => other is InternetDestination;

  @override
  int get hashCode => (InternetDestination).hashCode;

  @override
  String toString() => 'InternetDestination()';
}

/// The subnet of [iface].
final class LocalNetworkDestination extends RouteDestination {
  const LocalNetworkDestination(this.iface);

  final String iface;

  @override
  Map<String, Object?> toJson() => {'type': 'local_network', 'iface': iface};

  @override
  String get label => 'Local network $iface';

  @override
  bool operator ==(Object other) =>
      other is LocalNetworkDestination && other.iface == iface;

  @override
  int get hashCode => Object.hash('local_network', iface);

  @override
  String toString() => 'LocalNetworkDestination($iface)';
}

/// A custom IPv4 address or CIDR, e.g. `8.8.8.8/32`.
final class CidrDestination extends RouteDestination {
  const CidrDestination(this.cidr);

  final String cidr;

  @override
  Map<String, Object?> toJson() => {'type': 'cidr', 'cidr': cidr};

  @override
  String get label => cidr;

  @override
  bool operator ==(Object other) =>
      other is CidrDestination && other.cidr == cidr;

  @override
  int get hashCode => Object.hash('cidr', cidr);

  @override
  String toString() => 'CidrDestination($cidr)';
}

// ---------------------------------------------------------------------------
// Via

/// Where a route sends its traffic.
@immutable
sealed class RouteVia {
  const RouteVia();

  factory RouteVia.fromJson(Object? json) {
    const w = 'RouteVia';
    final m = _map(json, w);
    return switch (_string(m, 'type', w)) {
      'vpn' => VpnVia(_int(m, 'id', w)),
      'interface' => InterfaceVia(_string(m, 'iface', w)),
      'block' => const BlockVia(),
      final t => throw FormatException('$w JSON has unknown type "$t"', json),
    };
  }

  Map<String, Object?> toJson();

  /// e.g. "VPN Home", "wlan0", "Block". [vpnName] looks up a VPN's name;
  /// without one (or for an unknown id) it's "VPN 3".
  String label([String? Function(int id)? vpnName]);
}

/// Through the OpenVPN tunnel of config [id].
final class VpnVia extends RouteVia {
  const VpnVia(this.id);

  final int id;

  @override
  Map<String, Object?> toJson() => {'type': 'vpn', 'id': id};

  @override
  String label([String? Function(int id)? vpnName]) {
    final name = vpnName?.call(id);
    return name == null ? 'VPN $id' : 'VPN $name';
  }

  @override
  bool operator ==(Object other) => other is VpnVia && other.id == id;

  @override
  int get hashCode => Object.hash('vpn', id);

  @override
  String toString() => 'VpnVia($id)';
}

/// Through uplink [iface] and its gateway.
final class InterfaceVia extends RouteVia {
  const InterfaceVia(this.iface);

  final String iface;

  @override
  Map<String, Object?> toJson() => {'type': 'interface', 'iface': iface};

  @override
  String label([String? Function(int id)? vpnName]) => iface;

  @override
  bool operator ==(Object other) =>
      other is InterfaceVia && other.iface == iface;

  @override
  int get hashCode => Object.hash('interface', iface);

  @override
  String toString() => 'InterfaceVia($iface)';
}

/// Dropped.
final class BlockVia extends RouteVia {
  const BlockVia();

  @override
  Map<String, Object?> toJson() => {'type': 'block'};

  @override
  String label([String? Function(int id)? vpnName]) => 'Block';

  @override
  bool operator ==(Object other) => other is BlockVia;

  @override
  int get hashCode => (BlockVia).hashCode;

  @override
  String toString() => 'BlockVia()';
}

// ---------------------------------------------------------------------------
// Route

List<T> _entries<T>(
  Map<Object?, Object?> m,
  String key,
  String what,
  T Function(Object?) parse,
) {
  final raw = _list(m, key, what);
  if (raw.isEmpty) {
    throw FormatException('$what JSON "$key" must not be empty', m);
  }
  return List.unmodifiable(raw.map(parse));
}

/// One stored route and its live status.
@immutable
class PolicyRoute {
  const PolicyRoute({
    required this.id,
    required this.name,
    required this.enabled,
    required this.sources,
    required this.destinations,
    required this.via,
    required this.killSwitch,
    required this.dns,
    required this.status,
    required this.detail,
  });

  factory PolicyRoute.fromJson(Object? json) {
    const w = 'Route';
    final m = _map(json, w);
    return PolicyRoute(
      id: _int(m, 'id', w),
      name: _string(m, 'name', w),
      enabled: _bool(m, 'enabled', w),
      sources: _entries(m, 'sources', w, RouteSource.fromJson),
      destinations: _entries(m, 'destinations', w, RouteDestination.fromJson),
      via: RouteVia.fromJson(m['via']),
      killSwitch: _bool(m, 'kill_switch', w),
      dns: _optString(m, 'dns', w),
      status: RouteStatus.parse(_string(m, 'status', w)),
      detail: _optString(m, 'detail', w),
    );
  }

  /// `{"route": Route}` (create, update, enable, disable).
  factory PolicyRoute.fromWrappedJson(Object? json) {
    const w = 'RouteResponse';
    final m = _map(json, w);
    if (!m.containsKey('route')) {
      throw FormatException('$w JSON must contain "route"', json);
    }
    return PolicyRoute.fromJson(m['route']);
  }

  /// `{"routes": [Route]}` (reorder).
  static List<PolicyRoute> listFromJson(Object? json) {
    const w = 'Routes';
    final m = _map(json, w);
    return List.unmodifiable(_list(m, 'routes', w).map(PolicyRoute.fromJson));
  }

  /// 1–32.
  final int id;
  final String name;
  final bool enabled;
  final List<RouteSource> sources;
  final List<RouteDestination> destinations;
  final RouteVia via;

  /// Drop matching traffic while the target is down (ignored for Block).
  final bool killSwitch;

  /// DNS server for the Internet destination, or null (no redirect).
  final String? dns;
  final RouteStatus status;

  /// Short explanation of [status], or null.
  final String? detail;

  /// The same route with [enabled] changed (optimistic UI only).
  PolicyRoute withEnabled(bool enabled) => PolicyRoute(
    id: id,
    name: name,
    enabled: enabled,
    sources: sources,
    destinations: destinations,
    via: via,
    killSwitch: killSwitch,
    dns: dns,
    status: status,
    detail: detail,
  );

  /// One line, e.g. "Hotspot wlan1 → Internet via VPN Home".
  String summary([String? Function(int id)? vpnName]) {
    final from = sources.map((s) => s.label).join(', ');
    final to = destinations.map((d) => d.label).join(', ');
    return via is BlockVia
        ? '$from → $to blocked'
        : '$from → $to via ${via.label(vpnName)}';
  }

  /// The editable part, for an update.
  RouteRequest toRequest() => RouteRequest(
    name: name,
    enabled: enabled,
    sources: sources,
    destinations: destinations,
    via: via,
    killSwitch: killSwitch,
    dns: dns,
  );

  @override
  bool operator ==(Object other) =>
      other is PolicyRoute &&
      other.id == id &&
      other.name == name &&
      other.enabled == enabled &&
      listEquals(other.sources, sources) &&
      listEquals(other.destinations, destinations) &&
      other.via == via &&
      other.killSwitch == killSwitch &&
      other.dns == dns &&
      other.status == status &&
      other.detail == detail;

  @override
  int get hashCode => Object.hash(
    id,
    name,
    enabled,
    Object.hashAll(sources),
    Object.hashAll(destinations),
    via,
    killSwitch,
    dns,
    status,
    detail,
  );

  @override
  String toString() =>
      'PolicyRoute($id, $name, enabled: $enabled, $sources → $destinations '
      'via $via, killSwitch: $killSwitch, dns: $dns, ${status.name}, '
      'detail: $detail)';
}

/// Response of `GET /api/v1/routes`.
@immutable
class PolicyRouteList {
  const PolicyRouteList({required this.available, required this.routes});

  factory PolicyRouteList.fromJson(Object? json) {
    const w = 'RouteList';
    final m = _map(json, w);
    return PolicyRouteList(
      available: _bool(m, 'available', w),
      routes: List.unmodifiable(
        _list(m, 'routes', w).map(PolicyRoute.fromJson),
      ),
    );
  }

  /// Whether `ip`, `nft` and `sysctl` are installed on the Pi.
  final bool available;

  /// In order: the first matching route wins.
  final List<PolicyRoute> routes;

  @override
  String toString() =>
      'PolicyRouteList(available: $available, routes: ${routes.length})';
}

/// Body of `POST /api/v1/routes` and `PUT /api/v1/routes/{id}` (full
/// replace).
@immutable
class RouteRequest {
  const RouteRequest({
    required this.name,
    required this.enabled,
    required this.sources,
    required this.destinations,
    required this.via,
    required this.killSwitch,
    required this.dns,
  });

  final String name;
  final bool enabled;
  final List<RouteSource> sources;
  final List<RouteDestination> destinations;
  final RouteVia via;
  final bool killSwitch;

  /// Sent as `null` when there's no DNS redirect.
  final String? dns;

  Map<String, Object?> toJson() => {
    'name': name,
    'enabled': enabled,
    'sources': [for (final s in sources) s.toJson()],
    'destinations': [for (final d in destinations) d.toJson()],
    'via': via.toJson(),
    'kill_switch': killSwitch,
    'dns': dns,
  };

  @override
  String toString() =>
      'RouteRequest($name, enabled: $enabled, $sources → $destinations '
      'via $via, killSwitch: $killSwitch, dns: $dns)';
}

// ---------------------------------------------------------------------------
// Client-side validation, matching the backend rules (`core/routing`).
// Each returns null when valid, or a short user-facing error message.
// ---------------------------------------------------------------------------

final _ipv4 = RegExp(r'^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$');

/// The 32-bit value of a dotted IPv4 address, or null.
int? _parseIpv4(String s) {
  final m = _ipv4.firstMatch(s);
  if (m == null) return null;
  var v = 0;
  for (var i = 1; i <= 4; i++) {
    final o = int.parse(m.group(i)!);
    if (o > 255) return null;
    v = (v << 8) | o;
  }
  return v;
}

String _formatIpv4(int v) =>
    [(v >> 24) & 0xff, (v >> 16) & 0xff, (v >> 8) & 0xff, v & 0xff].join('.');

/// Result of [parseRouteCidr]: the normalized CIDR (`net/len`), or an error.
typedef CidrParse = ({String? cidr, String? error});

/// `a.b.c.d` or `a.b.c.d/0–32`, normalized to its network address with an
/// explicit prefix (a bare address becomes `/32`). `/0` is rejected.
CidrParse parseRouteCidr(String input) {
  final s = input.trim();
  if (s.isEmpty) return (cidr: null, error: 'Enter an IPv4 address or CIDR.');
  final slash = s.indexOf('/');
  final addr = slash < 0 ? s : s.substring(0, slash);
  var len = 32;
  if (slash >= 0) {
    final p = s.substring(slash + 1);
    final parsed = RegExp(r'^\d{1,2}$').hasMatch(p) ? int.parse(p) : null;
    if (parsed == null || parsed > 32) {
      return (cidr: null, error: 'The prefix must be 0–32.');
    }
    len = parsed;
  }
  final ip = _parseIpv4(addr);
  if (ip == null) {
    return (cidr: null, error: 'Enter an IPv4 address like 192.168.1.0/24.');
  }
  if (len == 0) {
    return (cidr: null, error: 'Use the Internet destination instead of /0.');
  }
  final mask = (0xffffffff << (32 - len)) & 0xffffffff;
  return (cidr: '${_formatIpv4(ip & mask)}/$len', error: null);
}

/// A DNS server: a unicast IPv4 address, not 0.0.0.0, broadcast or 127/8.
String? validateRouteDns(String input) {
  final ip = _parseIpv4(input.trim());
  if (ip == null) return 'Enter an IPv4 address like 1.1.1.1.';
  final first = ip >> 24;
  if (ip == 0 || ip == 0xffffffff || first == 127 || first >= 224) {
    return 'Enter a unicast address (not 0.0.0.0, 127.x or multicast).';
  }
  return null;
}

/// A route name: 1–64 characters, no control characters.
String? validateRouteName(String name) {
  if (name.isEmpty) return 'Enter a name.';
  if (name.runes.length > 64) return 'At most 64 characters.';
  if (name.runes.any((r) => r < 0x20 || r == 0x7f)) {
    return 'No control characters.';
  }
  return null;
}
