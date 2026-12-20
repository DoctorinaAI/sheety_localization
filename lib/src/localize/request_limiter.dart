import 'dart:async';
import 'dart:collection';

import 'localization_run.dart';

/// Limits concurrent localization requests and spaces the starts of attempts.
class RequestLimiter {
  /// Uses at least one worker. Zero requests per minute disables pacing.
  RequestLimiter({required int workers, required int requestsPerMinute})
      : _available = workers < 1 ? 1 : workers,
        _requestSpacing = requestsPerMinute <= 0
            ? 0
            : (Duration.microsecondsPerSecond * 60 / requestsPerMinute).ceil();

  int _available;
  final _waiters = Queue<Completer<void>>();
  final int _requestSpacing;
  final _clock = Stopwatch()..start();
  int _nextRequestAt = 0;

  /// Waits for a worker permit. Pair each acquisition with [release].
  Future<void> acquire() {
    if (_available > 0) {
      _available--;
      return Future<void>.value();
    }
    final completer = Completer<void>();
    _waiters.add(completer);
    return completer.future;
  }

  /// Returns a worker permit and wakes the first waiter, if any.
  void release() {
    if (_waiters.isNotEmpty) {
      _waiters.removeFirst().complete();
    } else {
      _available++;
    }
  }

  /// Waits for the next available start time, checking for cancellation.
  Future<void> waitForRequestSlot(LocalizationRun? run) async {
    while (true) {
      run?.throwIfStopped();
      final now = _clock.elapsedMicroseconds;
      final wait = _nextRequestAt - now;
      if (wait <= 0) {
        _nextRequestAt = now + _requestSpacing;
        return;
      }
      final delay = Duration(microseconds: wait);
      await (run?.delay(delay) ?? Future<void>.delayed(delay));
    }
  }

  /// Delays all new requests, for example after a provider asks for backoff.
  void pause(Duration delay) {
    if (delay <= Duration.zero) return;
    final resumeAt = _clock.elapsedMicroseconds + delay.inMicroseconds;
    if (resumeAt > _nextRequestAt) _nextRequestAt = resumeAt;
  }
}
