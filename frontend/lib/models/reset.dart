import 'package:flutter/foundation.dart';

// Typed models for the Pi's reset API (`/api/v1/reset`, HTTP only).
//
// All `fromJson` factories are strict on structure: a wrong type throws a
// [FormatException]. Nullable fields accept a missing key or `null`. Unknown
// enum values are tolerated (forward compatible): an unknown category is
// dropped from a report, an unknown status reads as failed.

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

/// One thing a reset can revert, in the order the Pi runs them.
enum ResetCategory {
  routes,
  hotspots,
  vpns,
  free,
  wifi,
  forwarding;

  /// The JSON name (`"routes"`, ...), or null for an unknown value.
  static ResetCategory? tryParse(String value) {
    for (final c in values) {
      if (c.name == value) return c;
    }
    return null;
  }
}

/// `POST /reset` body: the categories to reset.
///
/// Valid when at least one category is set and [forwarding] comes with
/// [routes] (enabled routes need forwarding). The Pi checks this too (400).
@immutable
class ResetRequest {
  const ResetRequest({
    required this.routes,
    required this.hotspots,
    required this.vpns,
    required this.free,
    required this.wifi,
    required this.forwarding,
  });

  /// Every category (the page's default).
  static const ResetRequest all = ResetRequest(
    routes: true,
    hotspots: true,
    vpns: true,
    free: true,
    wifi: true,
    forwarding: true,
  );

  factory ResetRequest.fromJson(Object? json) {
    const w = 'ResetRequest';
    final m = _map(json, w);
    return ResetRequest(
      routes: _bool(m, 'routes', w),
      hotspots: _bool(m, 'hotspots', w),
      vpns: _bool(m, 'vpns', w),
      free: _bool(m, 'free', w),
      wifi: _bool(m, 'wifi', w),
      forwarding: _bool(m, 'forwarding', w),
    );
  }

  final bool routes;
  final bool hotspots;
  final bool vpns;
  final bool free;
  final bool wifi;
  final bool forwarding;

  bool has(ResetCategory c) => switch (c) {
    ResetCategory.routes => routes,
    ResetCategory.hotspots => hotspots,
    ResetCategory.vpns => vpns,
    ResetCategory.free => free,
    ResetCategory.wifi => wifi,
    ResetCategory.forwarding => forwarding,
  };

  /// A copy with [c] set to [on]. Turning [routes] off also turns
  /// [forwarding] off (it depends on routes).
  ResetRequest withCategory(ResetCategory c, bool on) {
    final routes = c == ResetCategory.routes ? on : this.routes;
    return ResetRequest(
      routes: routes,
      hotspots: c == ResetCategory.hotspots ? on : hotspots,
      vpns: c == ResetCategory.vpns ? on : vpns,
      free: c == ResetCategory.free ? on : free,
      wifi: c == ResetCategory.wifi ? on : wifi,
      forwarding: routes && (c == ResetCategory.forwarding ? on : forwarding),
    );
  }

  /// At least one category, and forwarding only with routes.
  bool get valid => ResetCategory.values.any(has) && (!forwarding || routes);

  Map<String, Object?> toJson() => {
    'routes': routes,
    'hotspots': hotspots,
    'vpns': vpns,
    'free': free,
    'wifi': wifi,
    'forwarding': forwarding,
  };

  @override
  bool operator ==(Object other) =>
      other is ResetRequest &&
      other.routes == routes &&
      other.hotspots == hotspots &&
      other.vpns == vpns &&
      other.free == free &&
      other.wifi == wifi &&
      other.forwarding == forwarding;

  @override
  int get hashCode =>
      Object.hash(routes, hotspots, vpns, free, wifi, forwarding);

  @override
  String toString() => 'ResetRequest(${toJson()})';
}

/// How one category of a reset went.
enum ResetStatus {
  ok,
  partial,
  failed,
  skipped;

  /// Unknown values map to [failed] (never shows an unknown result as ok).
  static ResetStatus parse(String value) => switch (value) {
    'ok' => ok,
    'partial' => partial,
    'skipped' => skipped,
    _ => failed,
  };
}

/// The result of one category.
@immutable
class CategoryResult {
  const CategoryResult({
    required this.category,
    required this.status,
    required this.detail,
    required this.removed,
  });

  /// Null for a category this app doesn't know (see [ResetReport]).
  static CategoryResult? fromJson(Object? json) {
    const w = 'CategoryResult';
    final m = _map(json, w);
    final category = ResetCategory.tryParse(_string(m, 'category', w));
    final status = ResetStatus.parse(_string(m, 'status', w));
    final detail = _optString(m, 'detail', w);
    final removed = m['removed'];
    if (removed is! int || removed < 0) {
      throw FormatException(
        '$w JSON "removed" must be a non-negative integer',
        json,
      );
    }
    if (category == null) return null;
    return CategoryResult(
      category: category,
      status: status,
      detail: (detail == null || detail.trim().isEmpty) ? null : detail.trim(),
      removed: removed,
    );
  }

  final ResetCategory category;
  final ResetStatus status;

  /// What happened, in the Pi's words, or null.
  final String? detail;

  /// How many items were removed (routes, profiles, configs, ...).
  final int removed;

  @override
  String toString() =>
      'CategoryResult(${category.name}, ${status.name}, removed: $removed)';
}

/// The report of a finished reset, in the order the Pi ran the categories.
@immutable
class ResetReport {
  const ResetReport({required this.categories});

  factory ResetReport.fromJson(Object? json) {
    const w = 'ResetReport';
    final m = _map(json, w);
    return ResetReport(
      categories: List.unmodifiable([
        for (final c in _list(m, 'categories', w)) ?CategoryResult.fromJson(c),
      ]),
    );
  }

  final List<CategoryResult> categories;

  /// True when no category failed.
  bool get succeeded => categories.every((c) => c.status != ResetStatus.failed);

  @override
  String toString() => 'ResetReport($categories)';
}

/// Phase of the Pi's reset job.
enum ResetPhase {
  idle,
  running,
  done;

  /// Unknown values map to [idle] (forward compatible).
  static ResetPhase parse(String value) => switch (value) {
    'running' => running,
    'done' => done,
    _ => idle,
  };
}

/// `{"reset": ResetState}` from `GET` / `POST /reset`.
@immutable
class ResetState {
  const ResetState({
    required this.phase,
    required this.step,
    required this.request,
    required this.report,
    required this.startedAt,
    required this.finishedAt,
  });

  factory ResetState.fromJson(Object? json) {
    const w = 'ResetState';
    final m = _map(json, w);
    final step = _optString(m, 'step', w);
    final request = m['request'];
    final report = m['report'];
    return ResetState(
      phase: ResetPhase.parse(_string(m, 'state', w)),
      step: step == null ? null : ResetCategory.tryParse(step),
      request: request == null ? null : ResetRequest.fromJson(request),
      report: report == null ? null : ResetReport.fromJson(report),
      startedAt: _optString(m, 'started_at', w),
      finishedAt: _optString(m, 'finished_at', w),
    );
  }

  /// `{"reset": ResetState}`.
  factory ResetState.fromWrappedJson(Object? json) {
    const w = 'ResetStateResponse';
    final m = _map(json, w);
    if (!m.containsKey('reset')) {
      throw FormatException('$w JSON must contain "reset"', json);
    }
    return ResetState.fromJson(m['reset']);
  }

  final ResetPhase phase;

  /// The category running now (only while [phase] is running), or null.
  final ResetCategory? step;

  /// What the current or last reset was asked to do.
  final ResetRequest? request;

  /// The last finished reset's report (kept until the next reset or a
  /// restart of the Pi's service).
  final ResetReport? report;

  /// RFC 3339 timestamps, as sent (display only).
  final String? startedAt;
  final String? finishedAt;

  bool get running => phase == ResetPhase.running;

  @override
  String toString() =>
      'ResetState(${phase.name}, step: ${step?.name}, report: ${report != null})';
}
