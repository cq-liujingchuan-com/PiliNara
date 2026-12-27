import 'dart:async';

typedef PipPlaybackProbe = bool Function();
typedef PipPlaybackResume = Future<void> Function();
typedef PipPlaybackPositionProbe = int? Function();

/// Guards the hand-off from a full player page to the in-app PiP window.
///
/// The page that owns the Flutter texture is popped with a route transition.
/// Its disposal can reach the native player a few frames after the PiP overlay
/// is already visible, pausing playback natively. The Dart status may even
/// still say `playing` at that point, so checking [PlayerStatus] once in the
/// next frame is not enough. media_kit also sets `state.playing = true`
/// *before* it awaits the native reply, so a stalled hand-off shows the pause
/// icon while nothing moves. This keeper therefore also watches the playback
/// position: a player that claims to be playing but has not advanced for
/// [stallThreshold] is treated as paused and re-driven.
class PipPlaybackKeeper {
  PipPlaybackKeeper({
    required this.isOwner,
    required this.isPlaying,
    required this.isCompleted,
    required this.resume,
    bool Function()? isForeground,
    this.position,
    this.playingEvents,
    this.stallThreshold = const Duration(milliseconds: 450),
    DateTime Function()? now,
    this.schedule = defaultSchedule,
    this.repeatInterval,
    this.resumeTimeout = const Duration(seconds: 2),
  }) : isForeground = isForeground ?? _alwaysForeground,
       now = now ?? DateTime.now;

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
  /// Playback position in milliseconds. When provided together with
  /// [stallThreshold], a "playing" player whose position stops advancing is
  /// resumed as well.
  final PipPlaybackPositionProbe? position;

  /// Native/Dart playing-state notifications (media_kit `stream.playing`).
  /// A false event means a late hand-off pause just landed: react on the next
  /// event-loop turn instead of waiting for the next polling tick, which is
  /// what made the interruption visible for seconds on device.
  final Stream<bool>? playingEvents;

  /// A frozen position counts as stalled after this long. Kept short because
  /// the player's Dart state can claim playing while mpv is actually paused;
  /// by the time a poll notices, the picture has already been frozen for this
  /// whole window.
  final Duration stallThreshold;
  final DateTime Function() now;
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
  StreamSubscription<bool>? _playingSub;
  int _nextIndex = 0;
  int _generation = 0;
  bool _disposed = false;
  bool _resuming = false;
  bool _active = false;
  bool _wakeScheduled = false;
  bool get isRunning => _timer != null || _resuming;

  /// Whether this keeper is still observing and authorised to resume playback.
  /// Cleared by [stop], by every terminal condition in [_tick], and by
  /// [dispose], so an in-flight resume can re-check it before touching the
  /// player again.
  bool get isActive => _active && !_disposed;

  int? _lastPosition;
  DateTime? _lastProgressAt;

  /// True when the player reports playing but its position has not moved for
  /// at least [stallThreshold]. Returns false when no position probe is wired.
  bool _isStalled() {
    final probe = position;
    if (probe == null) return false;
    final current = probe();
    if (current == null) return false;
    final at = now();
    final last = _lastPosition;
    final lastAt = _lastProgressAt;
    if (last == null || lastAt == null || current != last) {
      _lastPosition = current;
      _lastProgressAt = at;
      return false;
    }
    return at.difference(lastAt) >= stallThreshold;
  }

  void _resetProgress() {
    _lastPosition = null;
    _lastProgressAt = null;
  }

  /// Call after the PiP overlay has been handed the player for an explicit
  /// manual "keep playing" transition. It does not change user intent: once
  /// the window has elapsed, or ownership is gone, or playback completed, it
  /// stops without touching the player.
  void start() {
    if (_disposed) return;
    _timer?.cancel();
    _timer = null;
    _resetProgress();
    _active = true;
    _playingSub ??= playingEvents?.listen(_onPlayingEvent, onError: (_) {});
    final generation = ++_generation;
    _schedule(generation, 0);
  }

  void _onPlayingEvent(bool playing) {
    if (_disposed || !_active) return;
    if (playing) {
      // Progress is flowing again; restart the stall clock.
      _lastProgressAt = now();
      return;
    }
    // The pause half of our own pulse also reports false. The attempt is
    // already running and must not be re-entered from inside its own event.
    if (_resuming) return;
    _wakeNow();
  }

  /// Runs the next scheduled tick immediately, keeping the same generation
  /// and schedule position. Cancelled timers and inactive keepers ignore it.
  void _wakeNow() {
    if (_disposed || !_active) return;
    _timer?.cancel();
    final generation = _generation;
    _timer = null;
    if (_wakeScheduled) return;
    final nextIndex = _nextIndex;
    _wakeScheduled = true;
    // v2.6.13: a Timer(Duration.zero) wake-up still waits for the next event
    // loop turn, behind timers already queued by the route animation. A pause
    // event is delivered in a microtask, so react in the same turn instead.
    // `_resuming` still guards the pulse itself, and `_wakeScheduled` collapses
    // a burst of false events into one wake-up.
    scheduleMicrotask(() {
      _wakeScheduled = false;
      if (_disposed || !_active || generation != _generation) return;
      unawaited(_tick(generation, nextIndex));
    });
  }

  void _schedule(int generation, int index) {
    if (_disposed || generation != _generation) return;
    // Position of the tick that the timer armed below will run.
    _nextIndex = index < schedule.length ? index + 1 : schedule.length;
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
    // A player that claims to be playing while the position is frozen (the
    // native reply never landed, or a late pause deactivated the audio
    // session after the first resume) needs the same re-drive.
    final playing = isPlaying();
    final stalled = playing && _isStalled();
    if ((!playing || stalled) && !_resuming) {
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
      // Give the player a fresh stall window before re-driving it again.
      _resetProgress();
      if (_disposed || generation != _generation) return;
    }
    _schedule(generation, nextIndex);
  }

  void _stopGeneration() {
    _active = false;
    _generation++;
    _timer?.cancel();
    _timer = null;
    _resetProgress();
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
    _active = false;
    _stopGeneration();
    unawaited(_playingSub?.cancel());
    _playingSub = null;
  }
}
