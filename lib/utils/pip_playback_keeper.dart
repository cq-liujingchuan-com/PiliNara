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
/// for the short hand-off window and reasserts the explicit play intent.
class PipPlaybackKeeper {
  PipPlaybackKeeper({
    required this.isOwner,
    required this.isPlaying,
    required this.isCompleted,
    required this.resume,
    bool Function()? isForeground,
    this.schedule = defaultSchedule,
  }) : isForeground = isForeground ?? _alwaysForeground;

  static const List<Duration> defaultSchedule = <Duration>[
    Duration.zero,
    Duration(milliseconds: 80),
    Duration(milliseconds: 180),
    Duration(milliseconds: 300),
    Duration(milliseconds: 450),
    Duration(milliseconds: 620),
    Duration(milliseconds: 820),
    Duration(milliseconds: 1050),
    Duration(milliseconds: 1350),
    Duration(milliseconds: 1650),
  ];

  static bool _alwaysForeground() => true;

  final PipPlaybackProbe isOwner;
  final PipPlaybackProbe isPlaying;
  final PipPlaybackProbe isCompleted;
  final PipPlaybackResume resume;
  final PipPlaybackProbe isForeground;
  final List<Duration> schedule;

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
      _timer?.cancel();
      _timer = null;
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
    // A hand-off pause is only transient. If the app is not in the
    // foreground, leaving playback paused is the expected behaviour.
    if (isForeground() && !isPlaying() && !_resuming) {
      _resuming = true;
      try {
        await resume();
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

  /// Cancels the observation, e.g. when the owning page is disposed.
  void dispose() {
    _disposed = true;
    _stopGeneration();
  }
}
