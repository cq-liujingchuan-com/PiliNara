import 'dart:async';

import 'package:PiliPlus/utils/pip_playback_keeper.dart';
import 'package:flutter_test/flutter_test.dart';

const _fast = <Duration>[
  Duration(milliseconds: 10),
  Duration(milliseconds: 10),
  Duration(milliseconds: 10),
  Duration(milliseconds: 10),
  Duration(milliseconds: 10),
  Duration(milliseconds: 10),
  Duration(milliseconds: 10),
  Duration(milliseconds: 10),
  Duration(milliseconds: 10),
  Duration(milliseconds: 10),
];

void main() {
  test(
    'reasserts play when native playback is paused late by page disposal',
    () async {
      var owner = true;
      var actualPlaying = true;
      var resumeCalls = 0;
      final keeper = PipPlaybackKeeper(
        isOwner: () => owner,
        isPlaying: () => actualPlaying,
        isCompleted: () => false,
        resume: () async {
          resumeCalls++;
          actualPlaying = true;
        },
        schedule: _fast,
      );
      keeper.start();
      await Future<void>.delayed(const Duration(milliseconds: 25));
      // The popped page finishes disposing here and pauses the native player.
      actualPlaying = false;
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(resumeCalls, 1);
      expect(actualPlaying, isTrue);
      expect(keeper.isRunning, isFalse);
      keeper.dispose();
    },
  );

  test(
    'resumes a player that is already paused when the overlay appears',
    () async {
      var actualPlaying = false;
      var resumeCalls = 0;
      final keeper = PipPlaybackKeeper(
        isOwner: () => true,
        isPlaying: () => actualPlaying,
        isCompleted: () => false,
        resume: () async {
          resumeCalls++;
          actualPlaying = true;
        },
        schedule: _fast,
      );
      keeper.start();
      await Future<void>.delayed(const Duration(milliseconds: 125));
      expect(resumeCalls, 1);
      keeper.dispose();
    },
  );

  test('never calls play while the player keeps playing', () async {
    var resumeCalls = 0;
    final keeper = PipPlaybackKeeper(
      isOwner: () => true,
      isPlaying: () => true,
      isCompleted: () => false,
      resume: () async => resumeCalls++,
      schedule: _fast,
    );
    keeper.start();
    await Future<void>.delayed(const Duration(milliseconds: 125));
    expect(resumeCalls, 0);
    keeper.dispose();
  });

  test('stops once PiP ownership is lost or playback completed', () async {
    var owner = false;
    var completed = true;
    var resumeCalls = 0;
    final keeper = PipPlaybackKeeper(
      isOwner: () => owner,
      isPlaying: () => false,
      isCompleted: () => completed,
      resume: () async => resumeCalls++,
      schedule: _fast,
    );
    keeper.start();
    await Future<void>.delayed(const Duration(milliseconds: 25));
    expect(keeper.isRunning, isFalse);
    owner = true;
    completed = true;
    keeper.start();
    await Future<void>.delayed(const Duration(milliseconds: 125));
    expect(resumeCalls, 0);
    keeper.dispose();
  });

  test(
    'retries after a failed resume and stays paused in the background',
    () async {
      var attempts = 0;
      var playing = false;
      final keeper = PipPlaybackKeeper(
        isOwner: () => true,
        isPlaying: () => playing,
        isCompleted: () => false,
        resume: () async {
          attempts++;
          if (attempts >= 2) playing = true;
        },
        schedule: _fast,
      );
      keeper.start();
      await Future<void>.delayed(const Duration(milliseconds: 125));
      expect(attempts, 2);
      keeper.dispose();

      var backgroundAttempts = 0;
      final background = PipPlaybackKeeper(
        isOwner: () => true,
        isPlaying: () => false,
        isCompleted: () => false,
        isForeground: () => false,
        resume: () async => backgroundAttempts++,
        schedule: _fast,
      );
      background.start();
      await Future<void>.delayed(const Duration(milliseconds: 125));
      expect(backgroundAttempts, 0);
      background.dispose();
    },
  );

  test('stop() hands playback back to the user immediately', () async {
    var actualPlaying = false;
    var resumeCalls = 0;
    final keeper = PipPlaybackKeeper(
      isOwner: () => true,
      isPlaying: () => actualPlaying,
      isCompleted: () => false,
      resume: () async {
        resumeCalls++;
        actualPlaying = true;
      },
      schedule: _fast,
    );
    keeper.start();
    // The user presses pause in the PiP window: supervision must stop and
    // must not turn the pause back into playback.
    keeper.stop();
    actualPlaying = false;
    await Future<void>.delayed(const Duration(milliseconds: 125));
    expect(resumeCalls, 0);
    expect(actualPlaying, isFalse);
    keeper.dispose();
  });

  test('continuous keeper resumes a pause that lands after the initial schedule', () async {
    var actualPlaying = true;
    var resumeCalls = 0;
    final keeper = PipPlaybackKeeper(
      isOwner: () => true,
      isPlaying: () => actualPlaying,
      isCompleted: () => false,
      resume: () async {
        resumeCalls++;
        actualPlaying = true;
      },
      schedule: _fast,
      repeatInterval: const Duration(milliseconds: 10),
    );
    keeper.start();
    // Wait until the dense initial schedule is exhausted and only the repeat
    // interval is left. A very late teardown pause must still be repaired.
    await Future<void>.delayed(const Duration(milliseconds: 180));
    expect(keeper.isRunning, isTrue);
    actualPlaying = false;
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(resumeCalls, 1);
    expect(actualPlaying, isTrue);
    keeper.dispose();
  });

  test('continuous keeper stops for good when the app leaves the foreground', () async {
    var foreground = true;
    var actualPlaying = true;
    var resumeCalls = 0;
    final keeper = PipPlaybackKeeper(
      isOwner: () => true,
      isPlaying: () => actualPlaying,
      isCompleted: () => false,
      isForeground: () => foreground,
      resume: () async {
        resumeCalls++;
        actualPlaying = true;
      },
      schedule: _fast,
      repeatInterval: const Duration(milliseconds: 10),
    );
    keeper.start();
    await Future<void>.delayed(const Duration(milliseconds: 25));
    foreground = false;
    actualPlaying = false;
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(resumeCalls, 0);
    expect(keeper.isRunning, isFalse);
    foreground = true;
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(resumeCalls, 0);
    expect(actualPlaying, isFalse);
    keeper.dispose();
  });

  test('user pause stops continuous keeper and pressing play re-arms it', () async {
    var actualPlaying = true;
    var resumeCalls = 0;
    final keeper = PipPlaybackKeeper(
      isOwner: () => true,
      isPlaying: () => actualPlaying,
      isCompleted: () => false,
      resume: () async {
        resumeCalls++;
        actualPlaying = true;
      },
      schedule: _fast,
      repeatInterval: const Duration(milliseconds: 10),
    );
    keeper.start();
    await Future<void>.delayed(const Duration(milliseconds: 25));
    keeper.stop();
    actualPlaying = false;
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(resumeCalls, 0);
    expect(actualPlaying, isFalse);
    // User presses play in the mini window: the keeper guards that intent too.
    keeper.start();
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(resumeCalls, 1);
    expect(actualPlaying, isTrue);
    keeper.dispose();
  });

  test('a hung resume attempt is abandoned and retried on the next tick', () async {
    var attempts = 0;
    var playing = false;
    final never = Completer<void>();
    final keeper = PipPlaybackKeeper(
      isOwner: () => true,
      isPlaying: () => playing,
      isCompleted: () => false,
      resume: () async {
        attempts++;
        if (attempts == 1) {
          // First attempt never completes (e.g. platform audio-session call hangs).
          await never.future;
          return;
        }
        playing = true;
      },
      schedule: _fast,
      repeatInterval: const Duration(milliseconds: 10),
      resumeTimeout: const Duration(milliseconds: 30),
    );
    keeper.start();
    await Future<void>.delayed(const Duration(milliseconds: 220));
    expect(attempts, greaterThanOrEqualTo(2));
    expect(playing, isTrue);
    keeper.dispose();
  });

  test('re-drives a player that claims playing while the picture is frozen', () async {
    // 真机现象：小窗按钮是暂停图标（Dart 状态 playing），但画面声音都没在播。
    // media_kit 的 play() 先把 state.playing 置 true 再等原生回执，状态会撒谎。
    var nativePlaying = false;
    var resumeCalls = 0;
    final started = DateTime.now();
    int position() => nativePlaying
        ? 5000 + DateTime.now().difference(started).inMilliseconds
        : 5000;
    final keeper = PipPlaybackKeeper(
      isOwner: () => true,
      isPlaying: () => true,
      isCompleted: () => false,
      position: position,
      resume: () async {
        resumeCalls++;
        nativePlaying = true;
      },
      schedule: _fast,
      repeatInterval: const Duration(milliseconds: 10),
      stallThreshold: const Duration(milliseconds: 40),
    );
    keeper.start();
    await Future<void>.delayed(const Duration(milliseconds: 240));
    expect(resumeCalls, 1);
    expect(nativePlaying, isTrue);
    keeper.dispose();
  });

  test('frozen playback keeps being retried even when every probe says playing', () async {
    var attempts = 0;
    final never = Completer<void>();
    final keeper = PipPlaybackKeeper(
      isOwner: () => true,
      isPlaying: () => true,
      isCompleted: () => false,
      position: () => 5000,
      resume: () async {
        attempts++;
        if (attempts == 1) await never.future;
      },
      schedule: _fast,
      repeatInterval: const Duration(milliseconds: 10),
      stallThreshold: const Duration(milliseconds: 35),
      resumeTimeout: const Duration(milliseconds: 25),
    );
    keeper.start();
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(attempts, greaterThanOrEqualTo(2));
    keeper.dispose();
  });

  test('advancing position never triggers a resume', () async {
    var resumeCalls = 0;
    final started = DateTime.now();
    final keeper = PipPlaybackKeeper(
      isOwner: () => true,
      isPlaying: () => true,
      isCompleted: () => false,
      position: () => 1000 + DateTime.now().difference(started).inMilliseconds,
      resume: () async => resumeCalls++,
      schedule: _fast,
      repeatInterval: const Duration(milliseconds: 10),
      stallThreshold: const Duration(milliseconds: 35),
    );
    keeper.start();
    await Future<void>.delayed(const Duration(milliseconds: 240));
    expect(resumeCalls, 0);
    keeper.dispose();
  });

  test('isActive gates an in-flight resume after the user takes control', () async {
    final gate = Completer<void>();
    final keeper = PipPlaybackKeeper(
      isOwner: () => true,
      isPlaying: () => false,
      isCompleted: () => false,
      resume: () async {
        await gate.future;
      },
      schedule: _fast,
    );
    expect(keeper.isActive, isFalse);
    keeper.start();
    expect(keeper.isActive, isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    // User pauses / closes the window while the resume pulse is in flight.
    keeper.stop();
    expect(keeper.isActive, isFalse);
    gate.complete();
    await Future<void>.delayed(const Duration(milliseconds: 60));
    // The late-finishing resume must observe isActive == false and not re-play.
    expect(keeper.isActive, isFalse);
    expect(keeper.isRunning, isFalse);
    keeper.dispose();
  });

  test('playing=false event wakes keeper immediately instead of waiting for poll', () async {
    var actualPlaying = true;
    var resumeCalls = 0;
    final events = StreamController<bool>.broadcast();
    final keeper = PipPlaybackKeeper(
      isOwner: () => true,
      isPlaying: () => actualPlaying,
      isCompleted: () => false,
      playingEvents: events.stream,
      resume: () async {
        resumeCalls++;
        actualPlaying = true;
      },
      // Long enough that only an event-driven wake-up can resume in time.
      schedule: const [Duration(seconds: 30)],
      repeatInterval: const Duration(seconds: 30),
    );
    keeper.start();
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(resumeCalls, 0);
    actualPlaying = false;
    events.add(false);
    await Future<void>.delayed(const Duration(milliseconds: 25));
    expect(resumeCalls, 1);
    expect(actualPlaying, isTrue);
    keeper.dispose();
    await events.close();
  });

  test('playing events do not resume after user stop or while pulse is in flight', () async {
    // Start paused so the first scheduled tick launches a resume.
    var actualPlaying = false;
    var resumeCalls = 0;
    final events = StreamController<bool>.broadcast();
    final gate = Completer<void>();
    final keeper = PipPlaybackKeeper(
      isOwner: () => true,
      isPlaying: () => actualPlaying,
      isCompleted: () => false,
      playingEvents: events.stream,
      resume: () async {
        resumeCalls++;
        // The pause half of our own pulse reports playing=false synchronously.
        actualPlaying = false;
        events.add(false);
        await gate.future;
        actualPlaying = true;
        events.add(true);
      },
      schedule: _fast,
      repeatInterval: const Duration(milliseconds: 10),
    );
    keeper.start();
    await Future<void>.delayed(const Duration(milliseconds: 30));
    // Only the first tick started a resume; its own pause event must not.
    expect(resumeCalls, 1);
    gate.complete();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(resumeCalls, 1);
    expect(actualPlaying, isTrue);
    // After the user pauses, native pause events must be ignored for good.
    keeper.stop();
    actualPlaying = false;
    events.add(false);
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(resumeCalls, 1);
    expect(actualPlaying, isFalse);
    keeper.dispose();
    await events.close();
  });

  test('isActive is true between start and terminal conditions', () async {
    var owner = true;
    final keeper = PipPlaybackKeeper(
      isOwner: () => owner,
      isPlaying: () => true,
      isCompleted: () => false,
      resume: () async {},
      schedule: _fast,
    );
    keeper.start();
    expect(keeper.isActive, isTrue);
    owner = false;
    await Future<void>.delayed(const Duration(milliseconds: 60));
    // Losing ownership terminates the generation and revokes authorisation.
    expect(keeper.isActive, isFalse);
    keeper.dispose();
  });

  test('a burst of playing=false events before the wake runs resumes only once', () async {
    var actualPlaying = true;
    var resumeCalls = 0;
    final events = StreamController<bool>.broadcast();
    final keeper = PipPlaybackKeeper(
      isOwner: () => true,
      isPlaying: () => actualPlaying,
      isCompleted: () => false,
      playingEvents: events.stream,
      resume: () async {
        resumeCalls++;
        actualPlaying = true;
      },
      schedule: const [Duration(seconds: 30)],
      repeatInterval: const Duration(seconds: 30),
    );
    keeper.start();
    await Future<void>.delayed(const Duration(milliseconds: 10));
    actualPlaying = false;
    events
      ..add(false)
      ..add(false)
      ..add(false);
    await Future<void>.delayed(const Duration(milliseconds: 25));
    expect(resumeCalls, 1);
    expect(actualPlaying, isTrue);
    keeper.dispose();
    await events.close();
  });

  test('stop after a synchronous pause event cancels the pending microtask wake', () async {
    var actualPlaying = true;
    var resumeCalls = 0;
    final events = StreamController<bool>.broadcast(sync: true);
    final keeper = PipPlaybackKeeper(
      isOwner: () => true,
      isPlaying: () => actualPlaying,
      isCompleted: () => false,
      playingEvents: events.stream,
      resume: () async {
        resumeCalls++;
        actualPlaying = true;
      },
      schedule: const [Duration(seconds: 30)],
      repeatInterval: const Duration(seconds: 30),
    );
    keeper.start();
    await Future<void>.delayed(const Duration(milliseconds: 10));
    actualPlaying = false;
    // The listener schedules its wake microtask here; the user pauses before it runs.
    events.add(false);
    keeper.stop();
    await Future<void>.delayed(const Duration(milliseconds: 25));
    expect(resumeCalls, 0);
    expect(actualPlaying, isFalse);
    keeper.dispose();
    await events.close();
  });
}
