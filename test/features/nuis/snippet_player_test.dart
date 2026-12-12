import 'package:conversationfit/features/nuis/snippet_player.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart' as ja;

/// Host-side coverage for the NUI playback transport seam. `JustAudioSnippetPlayer`
/// itself is not exercised end-to-end here — `setFilePath`/`play` need a
/// real platform audio session, which isn't available in a host test (same
/// reasoning as `buffer_replay_player_test.dart`) — so the pure state
/// mapping (`mapPlayingState`) is pulled out and tested directly:
/// `ja.PlayerState`/`ja.ProcessingState` are plain Dart types, constructible
/// without a platform channel. `StubSnippetPlayer` gets its own contract
/// coverage for the same playing/completed/paused semantics from the UI
/// side of the seam.
void main() {
  group('mapPlayingState', () {
    test('playing + ready is true', () {
      expect(
        mapPlayingState(ja.PlayerState(true, ja.ProcessingState.ready)),
        isTrue,
      );
    });

    test('playing + buffering is true (still advancing)', () {
      expect(
        mapPlayingState(ja.PlayerState(true, ja.ProcessingState.buffering)),
        isTrue,
      );
    });

    test('not playing (paused) is false regardless of processing state', () {
      expect(
        mapPlayingState(ja.PlayerState(false, ja.ProcessingState.ready)),
        isFalse,
      );
    });

    test(
        'playing=true + completed is false — the just_audio quirk this '
        'seam exists to hide (root cause of the stuck "Playing…" state)',
        () {
      expect(
        mapPlayingState(ja.PlayerState(true, ja.ProcessingState.completed)),
        isFalse,
      );
    });

    test('playing=true + idle is false (no source loaded yet)', () {
      expect(
        mapPlayingState(ja.PlayerState(true, ja.ProcessingState.idle)),
        isFalse,
      );
    });

    test('playing=true + loading is true (advancing towards ready)', () {
      expect(
        mapPlayingState(ja.PlayerState(true, ja.ProcessingState.loading)),
        isTrue,
      );
    });
  });

  group('StubSnippetPlayer', () {
    test('play records the path and reports playing', () async {
      final stub = StubSnippetPlayer();
      final states = <bool>[];
      final sub = stub.playingStates.listen(states.add);

      await stub.play('/incidents/x/audio.wav');
      await Future<void>.delayed(Duration.zero);

      expect(stub.playedPaths, ['/incidents/x/audio.wav']);
      expect(states, [true]);
      await sub.cancel();
    });

    test('play again while already playing restarts (recorded twice)',
        () async {
      final stub = StubSnippetPlayer();

      await stub.play('/incidents/x/audio.wav');
      await stub.play('/incidents/x/audio.wav');

      expect(stub.playedPaths, hasLength(2));
    });

    test('pause records the call and reports not-playing', () async {
      final stub = StubSnippetPlayer();
      final states = <bool>[];
      final sub = stub.playingStates.listen(states.add);

      await stub.play('/a.wav');
      await stub.pause();
      await Future<void>.delayed(Duration.zero);

      expect(stub.pauseCalls, 1);
      expect(states, [true, false]);
      await sub.cancel();
    });

    test('resume records the call and reports playing again', () async {
      final stub = StubSnippetPlayer();
      final states = <bool>[];
      final sub = stub.playingStates.listen(states.add);

      await stub.play('/a.wav');
      await stub.pause();
      await stub.resume();
      await Future<void>.delayed(Duration.zero);

      expect(stub.resumeCalls, 1);
      expect(states, [true, false, true]);
      await sub.cancel();
    });

    test('seek records the position and feeds positionStream', () async {
      final stub = StubSnippetPlayer();
      final positions = <Duration>[];
      final sub = stub.positionStream.listen(positions.add);

      await stub.seek(const Duration(seconds: 7));
      await Future<void>.delayed(Duration.zero);

      expect(stub.seekPositions, [const Duration(seconds: 7)]);
      expect(positions, [const Duration(seconds: 7)]);
      await sub.cancel();
    });

    test('stop records the call and reports not-playing (kept for '
        'compatibility)', () async {
      final stub = StubSnippetPlayer();
      final states = <bool>[];
      final sub = stub.playingStates.listen(states.add);

      await stub.play('/a.wav');
      await stub.stop();
      await Future<void>.delayed(Duration.zero);

      expect(stub.stopCalls, 1);
      expect(states, [true, false]);
      await sub.cancel();
    });

    test('emitCompleted reports not-playing and fires exactly one '
        'completedEvents event', () async {
      final stub = StubSnippetPlayer();
      final states = <bool>[];
      var completedCount = 0;
      final playingSub = stub.playingStates.listen(states.add);
      final completedSub = stub.completedEvents.listen((_) {
        completedCount++;
      });

      await stub.play('/a.wav');
      stub.emitCompleted();
      await Future<void>.delayed(Duration.zero);

      expect(states, [true, false]);
      expect(completedCount, 1);
      await playingSub.cancel();
      await completedSub.cancel();
    });

    test('emitPosition/emitDuration drive their streams directly', () async {
      final stub = StubSnippetPlayer();
      final positions = <Duration>[];
      final durations = <Duration?>[];
      final posSub = stub.positionStream.listen(positions.add);
      final durSub = stub.durationStream.listen(durations.add);

      stub.emitPosition(const Duration(seconds: 3));
      stub.emitDuration(const Duration(seconds: 30));
      await Future<void>.delayed(Duration.zero);

      expect(positions, [const Duration(seconds: 3)]);
      expect(durations, [const Duration(seconds: 30)]);
      await posSub.cancel();
      await durSub.cancel();
    });

    test('dispose closes every stream and is recorded', () async {
      final stub = StubSnippetPlayer();
      expect(stub.disposed, isFalse);

      await stub.dispose();

      expect(stub.disposed, isTrue);
      await expectLater(stub.playingStates, emitsDone);
      await expectLater(stub.positionStream, emitsDone);
      await expectLater(stub.durationStream, emitsDone);
      await expectLater(stub.completedEvents, emitsDone);
    });
  });
}
