import 'dart:async';

/// Cancellation shared by the row workers and their provider requests.
class LocalizationRun {
  /// Creates a scope that reports the first fatal error to [_onError].
  LocalizationRun(this._onError);

  static final _zoneKey = Object();

  /// The scope follows client calls through wrappers so concurrent runs can
  /// share a client and still cancel independently.
  static LocalizationRun? get current =>
      Zone.current[_zoneKey] as LocalizationRun?;

  final void Function(Object, StackTrace) _onError;
  final _onStop = <void Function()>{};
  bool _stopped = false;

  /// Whether this run was cancelled or hit a fatal error.
  bool get isStopped => _stopped;

  /// Starts the workers with this scope available to their client calls.
  T run<T>(T Function() body) => runZoned(body, zoneValues: {_zoneKey: this});

  /// Stops work and reports the original fatal error once.
  void fail(Object error, StackTrace stackTrace) {
    if (_stopped) return;
    stop();
    _onError(error, stackTrace);
  }

  /// Stops work when the stream is cancelled or a fatal error occurs.
  void stop() {
    if (_stopped) return;
    _stopped = true;
    for (final cancel in _onStop.toList()) {
      cancel();
    }
    _onStop.clear();
  }

  /// Exits a provider call before another attempt can start.
  void throwIfStopped() {
    if (_stopped) throw const _LocalizationStopped();
  }

  /// Registers cleanup for a pending operation and returns its unregister hook.
  void Function() whenStopped(void Function() cleanUp) {
    if (_stopped) {
      cleanUp();
    } else {
      _onStop.add(cleanUp);
    }
    return () => _onStop.remove(cleanUp);
  }

  /// Waits for [duration], waking early if the run stops.
  Future<void> delay(Duration duration) {
    final done = Completer<void>();
    final timer = Timer(duration, done.complete);
    final unregister = whenStopped(() {
      timer.cancel();
      if (!done.isCompleted) done.complete();
    });
    return done.future.whenComplete(unregister);
  }
}

class _LocalizationStopped implements Exception {
  const _LocalizationStopped();
}
