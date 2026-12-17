import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../api/pi_api_client.dart';
import '../../models/reset.dart';

/// What the reset page shows.
enum ResetView {
  /// The first `GET /reset` runs.
  loading,

  /// The category checkboxes (with the last report, if the Pi has one).
  form,

  /// A reset runs on the Pi; [ResetController.step] is the current step.
  running,

  /// The reset this page started or attached to is done; see
  /// [ResetController.report].
  finished,
}

/// Resets one Pi, over HTTP only.
///
/// [client] returns the dashboard's current HTTP client, or null when the
/// Pi is managed over BLE (no reset then). [open] reads the Pi's reset
/// state and attaches to a reset that is already running. While a reset
/// runs, `GET /reset` repeats every [pollInterval], for at most
/// [pollTimeout] per series; [checkAgain] starts a new series.
/// Nothing runs or notifies after [dispose].
class ResetController extends ChangeNotifier {
  ResetController({
    required PiApiClient? Function() client,
    required this._refreshToken,
    this.pollInterval = const Duration(seconds: 1),
    this.pollTimeout = const Duration(minutes: 5),
  }) : _clientOf = client;

  final PiApiClient? Function() _clientOf;
  final Future<bool> Function() _refreshToken;
  final Duration pollInterval;
  final Duration pollTimeout;

  ResetView _view = ResetView.loading;
  ResetRequest _selection = ResetRequest.all;
  ResetState? _state;
  String? _error;
  bool _starting = false;
  bool _timedOut = false;
  bool _ran = false;
  Timer? _pollTimer;
  DateTime? _pollDeadline;
  int _generation = 0;
  bool _disposed = false;

  /// Whether the Pi can be reset now (HTTP client present).
  bool get available => _clientOf() != null;

  ResetView get view => _view;

  /// The checked categories; all by default.
  ResetRequest get selection => _selection;

  /// The Pi's latest reset state, or null before the first answer.
  ResetState? get state => _state;

  /// The step running now (while [view] is running).
  ResetCategory? get step => _state?.step;

  /// The report of the finished reset, or the Pi's last report on the form.
  ResetReport? get report => _state?.report;

  /// Why the last request failed, or null.
  String? get error => _error;

  /// True while `POST /reset` runs.
  bool get starting => _starting;

  /// The poll series gave up before the reset finished.
  bool get timedOut => _timedOut;

  /// Whether this page started or attached to a reset (the dashboard then
  /// reloads).
  bool get ran => _ran;

  /// Whether [selection] can be sent.
  bool get canStart =>
      _view == ResetView.form && !_starting && available && _selection.valid;

  /// Checks or unchecks [category]. Forwarding can only be checked with
  /// routes; unchecking routes unchecks forwarding.
  void toggle(ResetCategory category, bool on) {
    if (_disposed || _starting || _view != ResetView.form) return;
    if (category == ResetCategory.forwarding && on && !_selection.routes) {
      return;
    }
    _selection = _selection.withCategory(category, on);
    _notify();
  }

  /// Reads the Pi's reset state: attaches to a running reset, else shows
  /// the form (with the last report, if any).
  Future<void> open() async {
    if (_disposed) return;
    final generation = ++_generation;
    _stopPolling();
    _view = ResetView.loading;
    _error = null;
    _notify();
    if (_clientOf() == null) {
      _view = ResetView.form;
      _notify();
      return;
    }
    try {
      final state = await _call((c) => c.getReset());
      if (_stale(generation)) return;
      _state = state;
      if (state.running) {
        _attach();
      } else {
        _view = ResetView.form;
      }
    } on PiApiException catch (e) {
      if (_stale(generation)) return;
      debugPrint('Reset: get failed (${e.kind.name})');
      _error = e.kind == PiApiErrorKind.notFound
          ? "This Pi's software doesn't support reset. Update it."
          : resetErrorText(e);
      _view = ResetView.form;
    }
    _notify();
  }

  /// `POST /reset` with [selection]. Call after the user confirmed.
  Future<void> start() async {
    if (_disposed || !canStart) return;
    final generation = ++_generation;
    _stopPolling();
    _starting = true;
    _error = null;
    _notify();
    try {
      final state = await _call((c) => c.startReset(_selection));
      if (_stale(generation)) return;
      _state = state;
      _ran = true;
      if (state.phase == ResetPhase.done) {
        _view = ResetView.finished;
      } else {
        // Idle right after a start means it hasn't begun yet: poll too.
        _attach();
      }
    } on PiApiException catch (e) {
      if (_stale(generation)) return;
      debugPrint('Reset: start failed (${e.kind.name})');
      if (isResetInProgress(e)) {
        // Someone else started one: follow it instead.
        _starting = false;
        _ran = true;
        _view = ResetView.running;
        _pollDeadline = null;
        _schedulePoll(immediately: true);
        _notify();
        return;
      }
      _error = e.kind == PiApiErrorKind.notFound
          ? "This Pi's software doesn't support reset. Update it."
          : resetErrorText(e);
    }
    _starting = false;
    _notify();
  }

  /// After a poll timeout: polls again for another [pollTimeout].
  void checkAgain() {
    if (_disposed || _view != ResetView.running) return;
    _generation++;
    _timedOut = false;
    _error = null;
    _pollDeadline = null;
    _schedulePoll(immediately: true);
    _notify();
  }

  void _attach() {
    _ran = true;
    _view = ResetView.running;
    _timedOut = false;
    _pollDeadline = null;
    _schedulePoll();
  }

  /// One `GET /reset` while running. Errors (the Pi may be busy taking
  /// down a hotspot or VPN) are shown and polling goes on until the
  /// deadline.
  Future<void> _poll() async {
    if (_disposed || _view != ResetView.running) return;
    final generation = ++_generation;
    try {
      final state = await _call((c) => c.getReset());
      if (_stale(generation)) return;
      _state = state;
      _error = null;
      if (state.running) {
        _schedulePoll();
      } else {
        // Done (or idle after a service restart: nothing more to wait for).
        _stopPolling();
        _view = ResetView.finished;
      }
    } on PiApiException catch (e) {
      if (_stale(generation)) return;
      debugPrint('Reset: poll failed (${e.kind.name})');
      _error = resetErrorText(e);
      _schedulePoll();
    }
    _notify();
  }

  void _schedulePoll({bool immediately = false}) {
    if (_disposed) return;
    final now = DateTime.now();
    final deadline = _pollDeadline ??= now.add(pollTimeout);
    _pollTimer?.cancel();
    _pollTimer = null;
    if (!now.isBefore(deadline)) {
      // Gave up on this series; [checkAgain] starts a new one.
      _timedOut = true;
      return;
    }
    _pollTimer = Timer(immediately ? Duration.zero : pollInterval, () {
      _pollTimer = null;
      unawaited(_poll());
    });
  }

  void _stopPolling() {
    _pollTimer?.cancel();
    _pollTimer = null;
    _pollDeadline = null;
  }

  /// Runs [op] with the current client; on a 401 refreshes the token once
  /// and retries with the new client.
  Future<T> _call<T>(Future<T> Function(PiApiClient c) op) async {
    try {
      return await op(_requireClient());
    } on PiApiException catch (e) {
      if (e.kind != PiApiErrorKind.unauthorized) rethrow;
      if (_disposed || !await _refreshToken()) rethrow;
      return await op(_requireClient());
    }
  }

  PiApiClient _requireClient() =>
      _clientOf() ??
      (throw const PiApiException(PiApiErrorKind.unreachable, 'No network.'));

  bool _stale(int generation) => _disposed || generation != _generation;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _pollTimer?.cancel();
    _pollTimer = null;
    super.dispose();
  }
}

/// Short user-facing text for a failed reset request.
String resetErrorText(PiApiException e) {
  if (isResetInProgress(e)) return resetInProgressText;
  return switch (e.kind) {
    PiApiErrorKind.unauthorized =>
      "The Pi rejected the app's API token. Reload and retry.",
    PiApiErrorKind.busy || PiApiErrorKind.conflict =>
      'The Pi is busy with another change. Wait and retry.',
    PiApiErrorKind.notFound => "The Pi doesn't know this request. Update it.",
    PiApiErrorKind.invalid => _serverDetail(e.message),
    PiApiErrorKind.unavailable =>
      "A tool the reset needs isn't available on the Pi. Retry.",
    PiApiErrorKind.unreachable =>
      "Can't reach the Pi. Check this phone's network and retry.",
    PiApiErrorKind.protocol => 'The Pi sent an unexpected answer. Retry.',
  };
}

/// The server's `{"error"}` text without the core's kind prefix
/// (`invalid input: `, ...), as a sentence.
String _serverDetail(String message) {
  var m = message.trim();
  const prefixes = ['invalid input:', 'conflict:', 'busy:', 'not found:'];
  for (final p in prefixes) {
    if (m.toLowerCase().startsWith(p)) {
      m = m.substring(p.length).trim();
      break;
    }
  }
  if (m.isEmpty) return 'The Pi refused the request.';
  m = m[0].toUpperCase() + m.substring(1);
  return m.endsWith('.') ? m : '$m.';
}
