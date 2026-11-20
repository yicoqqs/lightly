import 'dart:async';

enum SyncAttempt { success, unchanged, retry, deferred, blocked }

/// Coalesces local edits, polls remote state and prevents local edits from
/// bypassing a network failure's backoff. Manual requests bypass the timers.
class BrowserSyncScheduler {
  BrowserSyncScheduler({
    required this.run,
    required this.onChanged,
    DateTime Function()? now,
    this.pollInterval = const Duration(minutes: 5),
    this.debounce = const Duration(seconds: 5),
  }) : now = now ?? DateTime.now;

  final Future<SyncAttempt> Function(bool localOnly) run;
  final void Function() onChanged;
  final DateTime Function() now;
  final Duration pollInterval;
  final Duration debounce;
  Timer? _remote;
  Timer? _local;
  DateTime? _remoteDue;
  DateTime? _localDue;
  bool _enabled = false;
  bool _running = false;
  bool _dirty = false;
  bool _blocked = false;
  int _failures = 0;
  int _generation = 0;
  Duration? retryAfter;

  bool get backingOff => _failures > 0;
  DateTime? get nextAttempt {
    if (!_enabled || _blocked || _running) return null;
    if (_localDue == null) return _remoteDue;
    if (_remoteDue == null) return _localDue;
    return _localDue!.isBefore(_remoteDue!) ? _localDue : _remoteDue;
  }

  void start() {
    stop();
    _enabled = true;
    _failures = 0;
    _blocked = false;
    _scheduleRemote(Duration.zero);
  }

  void stop() {
    _generation++;
    _enabled = false;
    _remote?.cancel();
    _local?.cancel();
    _remoteDue = _localDue = null;
    _dirty = false;
    onChanged();
  }

  void localChanged() {
    if (!_enabled || _blocked) return;
    _dirty = true;
    if (_running || backingOff) return;
    _scheduleLocal();
  }

  void _scheduleLocal() {
    _local?.cancel();
    _localDue = now().add(debounce);
    _local = Timer(debounce, () => _execute(true));
    onChanged();
  }

  void _scheduleRemote(Duration delay) {
    _remote?.cancel();
    _remoteDue = now().add(delay);
    _remote = Timer(delay, () => _execute(false));
    onChanged();
  }

  Future<void> _execute(bool localOnly) async {
    if (!_enabled || _blocked || _running) return;
    final generation = _generation;
    final previousDue = _remoteDue;
    _remote?.cancel();
    _local?.cancel();
    _remoteDue = _localDue = null;
    _dirty = false;
    _running = true;
    onChanged();
    var result = SyncAttempt.retry;
    try {
      result = await run(localOnly);
    } catch (_) {
      // Scheduler callbacks must not escape as unhandled asynchronous errors.
    } finally {
      _running = false;
      if (_enabled && generation == _generation) {
        if (result == SyncAttempt.unchanged && previousDue != null) {
          final remaining = previousDue.difference(now());
          _scheduleRemote(remaining.isNegative ? Duration.zero : remaining);
          if (_dirty && !backingOff) _scheduleLocal();
        } else {
          _finish(result);
        }
      }
    }
  }

  /// Call stop() before a manual operation, then resume with its result.
  void resumeAfterManual(SyncAttempt result) {
    _enabled = true;
    _blocked = false;
    _finish(result);
  }

  void _finish(SyncAttempt result) {
    if (result == SyncAttempt.deferred) {
      _failures = 0;
      retryAfter = null;
      _scheduleRemote(debounce);
      return;
    }
    if (result == SyncAttempt.blocked) {
      _blocked = true;
      _dirty = false;
      onChanged();
      return;
    }
    if (result == SyncAttempt.retry) {
      _failures++;
      final minutes = 1 << (_failures > 5 ? 5 : _failures - 1);
      var delay = Duration(minutes: minutes > 30 ? 30 : minutes);
      if (retryAfter != null && retryAfter! > delay) delay = retryAfter!;
      retryAfter = null;
      _scheduleRemote(delay);
      return;
    }
    _failures = 0;
    retryAfter = null;
    _scheduleRemote(pollInterval);
    if (_dirty) _scheduleLocal();
  }
}
