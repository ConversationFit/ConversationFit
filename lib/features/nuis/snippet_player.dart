import 'dart:async';

import 'package:just_audio/just_audio.dart' as ja;

/// Playback seam for a persisted NUI's audio, with pause, seek and position
/// support matching [BufferReplayPlayer].
///
/// The production implementation MUST read [play]'s [filePath] in place —
/// it already lives inside the app sandbox, under an NUI bundle at
/// `<appSupport>/incidents/<name>/` — and MUST NEVER copy the audio
/// anywhere else.
abstract class SnippetPlayer {
  /// Loads [filePath] and plays it from the start. Calling this again —
  /// including while already playing, paused, or completed — restarts from
  /// the beginning; there's no separate replay method. This is also the
  /// only way to resume after [completedEvents] has fired (see
  /// [JustAudioSnippetPlayer]'s doc comment on the `completed` quirk).
  Future<void> play(String filePath);

  /// Loads [filePath], seeks to [position] and plays from there. Like [play],
  /// it always reloads, so it also works after [completedEvents].
  Future<void> playFrom(String filePath, Duration position);

  /// Continues playback from the current (paused) position. Unlike [play],
  /// this does not reload the file. Calling it in the `completed` state is
  /// a no-op as far as audible playback goes — use [play] to restart.
  Future<void> resume();

  Future<void> pause();

  /// Seeks to [position] within the currently loaded file.
  Future<void> seek(Duration position);

  /// Kept for compatibility with callers that still model transport as a
  /// binary play/stop toggle. Prefer [pause] + [seek]`(Duration.zero)` for
  /// new UI, which is what the detail screen's transport row
  /// uses instead of a dedicated stop control.
  Future<void> stop();

  /// Emits the current playing/paused state; UIs drive their play/pause
  /// icon off this rather than tracking it themselves. Reports `false` once
  /// playback reaches the `completed` or `idle` processing state, even
  /// though `just_audio`'s own `playing` flag stays `true` there (see
  /// [JustAudioSnippetPlayer]'s doc comment) — that mismatch was the root
  /// cause of the detail screen sticking at "Playing…" after natural end.
  Stream<bool> get playingStates;

  /// Current playback position, ticking while playing.
  Stream<Duration> get positionStream;

  /// Total duration of the loaded file. `null` before it is known.
  Stream<Duration?> get durationStream;

  /// Fires once each time playback reaches its natural end (transitions
  /// into the `completed` processing state) — never on [pause] or [stop].
  /// UIs use this to reset their icon/slider to the start rather than
  /// polling [playingStates] for the (misleadingly still-`true`) raw
  /// `just_audio` state.
  Stream<void> get completedEvents;

  Future<void> dispose();
}

/// Maps a raw `just_audio` [ja.PlayerState] to the [SnippetPlayer.playingStates]
/// contract: `true` only while audio is actually advancing, `false` once
/// processing has reached `completed` or `idle` — `just_audio` leaves
/// `state.playing` as `true` in both of those (see
/// [JustAudioSnippetPlayer]'s doc comment), which this corrects. Pulled out
/// as a pure function — like `clampSeekPosition` in
/// `buffer_replay_player.dart` — so the mapping is unit-testable without a
/// platform audio session: [ja.PlayerState] and [ja.ProcessingState] are
/// plain Dart types, constructible in a host test with no channel involved.
bool mapPlayingState(ja.PlayerState state) =>
    state.playing &&
    state.processingState != ja.ProcessingState.completed &&
    state.processingState != ja.ProcessingState.idle;

/// Production [SnippetPlayer] backed by `just_audio`. `setFilePath` loads
/// straight from [filePath] — no staging copy, satisfying the "never copy
/// audio outside the bundle" constraint by construction.
class JustAudioSnippetPlayer implements SnippetPlayer {
  final ja.AudioPlayer _player;

  /// The default player opts out of audio-focus handling entirely.
  /// Capture's `record` plugin holds/re-requests `AUDIOFOCUS_GAIN` for the
  /// active mic — Android permits simultaneous playback and recording, but
  /// just_audio's default `audio_session` integration doesn't know that: it
  /// requests focus on play and, by default, reacts to
  /// `onAudioFocusChange(-1)` (focus lost to the recorder) by pausing
  /// itself. `handleInterruptions: false` stops
  /// it reacting to focus loss; `androidApplyAudioAttributes: false` and
  /// `handleAudioSessionActivation: false` stop it requesting/activating
  /// focus in the first place. Only the default changes here — an injected
  /// [player] (tests) is unaffected.
  JustAudioSnippetPlayer({ja.AudioPlayer? player})
      : _player = player ??
            ja.AudioPlayer(
              handleInterruptions: false,
              androidApplyAudioAttributes: false,
              handleAudioSessionActivation: false,
            );

  @override
  Future<void> play(String filePath) async {
    await _player.setFilePath(filePath);
    await _player.play();
  }

  @override
  Future<void> playFrom(String filePath, Duration position) async {
    await _player.setFilePath(filePath);
    await _player.seek(position);
    await _player.play();
  }

  @override
  Future<void> resume() => _player.play();

  @override
  Future<void> pause() => _player.pause();

  @override
  Future<void> seek(Duration position) => _player.seek(position);

  @override
  Future<void> stop() => _player.stop();

  @override
  Stream<bool> get playingStates =>
      _player.playerStateStream.map(mapPlayingState).distinct();

  @override
  Stream<Duration> get positionStream => _player.positionStream;

  @override
  Stream<Duration?> get durationStream => _player.durationStream;

  /// `just_audio` quirk this seam exists to hide: reaching the `completed`
  /// processing state does not flip `PlayerState.playing` back to `false`
  /// — the raw stream keeps reporting `playing: true` forever after natural
  /// end, which is what left the detail screen stuck on "Playing…". This
  /// derives the transition edge off `processingState` alone (`.distinct()`
  /// collapses the repeated `completed` states `just_audio` emits, e.g. on
  /// a subsequent no-op state change, into a single event) so it fires
  /// exactly once per natural end, independent of the stuck `playing` flag.
  ///
  /// Resuming after `completed` needs a reload — `just_audio`'s `play()`
  /// on a player already sitting in `completed` does not restart playback.
  /// [play] already reloads via `setFilePath`, which is why the UI is
  /// documented to call `play(path)` (not [resume]) to restart from a
  /// completed state.
  @override
  Stream<void> get completedEvents => _player.playerStateStream
      .map((state) => state.processingState)
      .distinct()
      .where((processingState) => processingState == ja.ProcessingState.completed)
      .map((_) {});

  @override
  Future<void> dispose() => _player.dispose();
}

/// Widget-test double: records every [play]/[resume]/[pause]/[seek]/[stop]
/// call and lets the test drive [playingStates]/[positionStream]/
/// [durationStream]/[completedEvents] directly, so transport UI wiring can
/// be verified without a real audio plugin (none is registered in the
/// widget-test harness).
class StubSnippetPlayer implements SnippetPlayer {
  final List<String> playedPaths = [];
  int resumeCalls = 0;
  int pauseCalls = 0;
  int stopCalls = 0;
  final List<Duration> seekPositions = [];
  bool disposed = false;

  final StreamController<bool> _playingController =
      StreamController<bool>.broadcast();
  final StreamController<Duration> _positionController =
      StreamController<Duration>.broadcast();
  final StreamController<Duration?> _durationController =
      StreamController<Duration?>.broadcast();
  final StreamController<void> _completedController =
      StreamController<void>.broadcast();

  @override
  Future<void> play(String filePath) async {
    playedPaths.add(filePath);
    _playingController.add(true);
  }

  @override
  Future<void> playFrom(String filePath, Duration position) async {
    playedPaths.add(filePath);
    seekPositions.add(position);
    _positionController.add(position);
    _playingController.add(true);
  }

  @override
  Future<void> resume() async {
    resumeCalls++;
    _playingController.add(true);
  }

  @override
  Future<void> pause() async {
    pauseCalls++;
    _playingController.add(false);
  }

  @override
  Future<void> seek(Duration position) async {
    seekPositions.add(position);
    _positionController.add(position);
  }

  @override
  Future<void> stop() async {
    stopCalls++;
    _playingController.add(false);
  }

  @override
  Stream<bool> get playingStates => _playingController.stream;

  @override
  Stream<Duration> get positionStream => _positionController.stream;

  @override
  Stream<Duration?> get durationStream => _durationController.stream;

  @override
  Stream<void> get completedEvents => _completedController.stream;

  /// Test hook: drives [positionStream] directly, mirroring how a real
  /// player ticks position during playback.
  void emitPosition(Duration position) => _positionController.add(position);

  /// Test hook: drives [durationStream] directly, mirroring a real
  /// player resolving duration after load.
  void emitDuration(Duration? duration) => _durationController.add(duration);

  /// Test hook: simulates reaching natural end — flips [playingStates] to
  /// `false` and fires exactly one [completedEvents] event, mirroring
  /// [JustAudioSnippetPlayer]'s fixed mapping (never the raw `just_audio`
  /// "stays playing" quirk).
  void emitCompleted() {
    _playingController.add(false);
    _completedController.add(null);
  }

  @override
  Future<void> dispose() async {
    disposed = true;
    await _playingController.close();
    await _positionController.close();
    await _durationController.close();
    await _completedController.close();
  }
}
