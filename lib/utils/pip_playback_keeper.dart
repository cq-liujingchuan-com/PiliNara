import 'dart:async';

typedef PipPlaybackProbe = bool Function();
typedef PipPlaybackResume = Future<void> Function();

/// Guards the hand-off from a full player page to the in-app PiP window.
///
/// The page that owns the Flutter texture is popped with a route transition.
/// Its disposal can reach the native player a few frames after the PiP overlay
/// is already visible, pausing playback natively. The Dart status may even
/// still say `playing` at that point, so checking [PlayerStatus] once in the
/// next frame is not enough. This keeper watches the *actual* playback state
/// and keeps watching for as long as the PiP session keeps the explicit play
/// intent (a late teardown pause can land well after the route animation).
class PipPlaybackKeeper {
  PipPlaybackKeeper({
    required this.isOwner,
    required this.isPlaying,
    required this.isCompleted,
    required this.resume,
    bool Function()? isForeground,
    this.schedule = defaultSchedule,
    this.repeatInterval,
    this.resumeTimeout = const Duration(seconds: 2),
  }) : isForeground = isForeground ?? _alwaysForeground;

  /// Covers the whole route teardown, not just one animation: the popped
  /// page can be unmounted before GetX runs its delayed onClose, and a stale
  /// pause may land after that. The supervisor lives in the PiP service (not
  /// in the popped page State), so unmounting cannot stop the observation.
  static const List<Duration> defaultSchedule = <Duration>[
    Duration.zero,
    Duration(milliseconds: 60),
    Duration(milliseconds: 140),
    Duration(milliseconds: 240),
    Duration(milliseconds: 360),
    Duration(milliseconds: 500),
    Duration(milliseconds: 680),
    Duration(milliseconds: 900),
    Duration(milliseconds: 1160),
    Duration(milliseconds: 1460),
    Duration(milliseconds: 1800),
    Duration(milliseconds: 2200),
    Duration(milliseconds: 2650),
    Duration(milliseconds: 3150),
    Duration(milliseconds: 3700),
    Duration(milliseconds: 4300),
    Duration(milliseconds: 5000),
  ];

  static bool _alwaysForeground() => true;

  final PipPlaybackProbe isOwner;
  final PipPlaybackProbe isPlaying;
  final PipPlaybackProbe isCompleted;
  final PipPlaybackResume resume;
  final PipPlaybackProbe isForeground;
  final List<Duration> schedule;

  /// When non-null, observation continues after [schedule] with this interval
  /// until ownership is lost, the app leaves the foreground, or the user takes
  /// playback control. The initial dense schedule still covers route teardown.
  final Duration? repeatInterval;

  /// Upper bound on a single [resume] attempt. A resume that never completes
  /// (e.g. a platform audio-session call that hangs during the hand-off) must
  /// not wedge the keeper: the attempt is abandoned and the next tick retries.
  final Duration? resumeTimeout;

  Timer? _timer;
  int _generation = 0;
  bool _disposed = false;
  bool _resuming = false;
  bool get isRunning => _timer != null || _resuming;

  /// Call after the PiP overlay has been handed the player for an explicit
  /// manual "keep playing" transition. It does not change user intent: once
  /// the window has elapsed, or ownership is gone, or playback completed, it
  /// stops without touching the player.
  void start() {
    if (_disposed) return;
    _timer?.cancel();
    _timer = null;
    final generation = ++_generation;
    _schedule(generation, 0);
  }

  void _schedule(int generation, int index) {
    if (_disposed || generation != _generation) return;
    if (index >= schedule.length) {
      final repeat = repeatInterval;
      if (repeat == null) {
        _timer?.cancel();
        _timer = null;
        return;
      }
      _timer?.cancel();
      _timer = Timer(repeat, () => _tick(generation, schedule.length));
      return;
    }
    _timer?.cancel();
    _timer = Timer(schedule[index], () => _tick(generation, index + 1));
  }

  Future<void> _tick(int generation, int nextIndex) async {
    _timer = null;
    if (_disposed || generation != _generation) return;
    if (!isOwner()) {
      _stopGeneration();
      return;
    }
    if (isCompleted()) {
      _stopGeneration();
      return;
    }
    // Leaving the foreground hands playback intent to the system (background
    // audio / native PiP). Stop permanently instead of resuming on return;
    // the player page's lifecycle handler owns that resume.
    if (!isForeground()) {
      _stopGeneration();
      return;
    }
    // A hand-off pause is only transient. If the app is not in the
    // foreground, leaving playback paused is the expected behaviour.
    if (!isPlaying() && !_resuming) {
      _resuming = true;
      try {
        final attempt = resume();
        final timeout = resumeTimeout;
        await (timeout == null ? attempt : attempt.timeout(timeout));
      } catch (_) {
        // Keep observing: a later retry may still succeed once the native
        // player is ready; ownership/completion checks bound the attempts.
      } finally {
        _resuming = false;
      }
      if (_disposed || generation != _generation) return;
    }
    _schedule(generation, nextIndex);
  }

  void _stopGeneration() {
    _generation++;
    _timer?.cancel();
    _timer = null;
  }

  /// Stops observing without preventing a later [start] on the same keeper.
  /// Used when the hand-off ends for a reason other than disposal (PiP
  /// closed, ownership changed) or when the user takes control of playback.
  void stop() {
    _stopGeneration();
  }

  /// Cancels the observation, e.g. when the owning page is disposed.
  void dispose() {
    _disposed = true;
    _stopGeneration();
  }
}
