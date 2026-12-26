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
}
