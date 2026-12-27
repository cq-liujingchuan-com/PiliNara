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
}
