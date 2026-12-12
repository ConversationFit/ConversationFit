// just_audio marks its whole byte-source API (StreamAudioSource /
// StreamAudioResponse) @experimental. It is the
// way to play the frozen snapshot without writing audio to disk, and the
// BufferReplayPlayer seam isolates a swap if upstream changes it.
// ignore_for_file: experimental_member_use

import 'dart:async';
import 'dart:typed_data';

import 'package:just_audio/just_audio.dart' as ja;

import '../stt/wav_writer.dart';

/// Playback seam for the frozen RAM snapshot a manual-flag review scrubs.
/// Unlike [SnippetPlayer] (file-based: reads a persisted
/// bundle from disk), a [BufferReplayPlayer] never touches disk — [load]
/// takes raw PCM straight from the snapshot, and the production
/// implementation serves it to the platform audio session out of RAM.
/// A review that's scrubbed,
/// listened to, and cancelled (or confirmed with persistence disabled)
/// leaves no trace on disk beyond whatever bundle gets written, if any.
abstract class BufferReplayPlayer {
  /// Loads [samples] (mono, signed 16-bit PCM at [sampleRateHz]) for
  /// playback from the start. [duration] is only valid after this
  /// completes.
  Future<void> load({required List<int> samples, required int sampleRateHz});

  Future<void> play();

  Future<void> pause();

  /// Seeks to [position], clamped to `[Duration.zero, duration]`.
  Future<void> seek(Duration position);

  Stream<Duration> get positionStream;

  /// Valid after [load]; `Duration.zero` before.
  Duration get duration;

  Future<void> dispose();
}

/// Renders [samples] to a WAV byte buffer via [buildPcm16WavBytes]. Split
/// out of [JustAudioBufferReplayPlayer.load] — not annotated
/// `@visibleForTesting` since `meta` isn't a declared dependency here —
/// so a host test can check the rendered bytes without going anywhere
/// near just_audio's platform channel: `load` itself can't run in a host
/// test (`setAudioSource` needs a real platform audio session), but this
/// pure step can.
Uint8List renderSnapshotWav({
  required List<int> samples,
  required int sampleRateHz,
}) =>
    buildPcm16WavBytes(samples: samples, sampleRateHz: sampleRateHz);

/// Clamps a requested seek [position] to `[Duration.zero, duration]`.
/// Split out of [JustAudioBufferReplayPlayer.seek] so the clamp itself is
/// unit-testable without a platform audio session.
Duration clampSeekPosition(Duration position, Duration duration) {
  if (position < Duration.zero) return Duration.zero;
  if (position > duration) return duration;
  return position;
}

/// Serves [wavBytes] to just_audio in byte-range chunks straight out of
/// RAM — the only place this seam touches just_audio's `StreamAudioSource`
/// API, without a disk-backed intermediate. Dart's library privacy is
/// per-file, and the host test for [JustAudioBufferReplayPlayer] needs to
/// drive [request] directly — calling it, unlike
/// `AudioPlayer.setAudioSource`, never touches a platform channel — so
/// this is left public rather than underscore-private (not annotated
/// `@visibleForTesting` since `meta` isn't a declared dependency here).
/// Production code only ever constructs one from within
/// [JustAudioBufferReplayPlayer.load].
class InMemoryWavAudioSource extends ja.StreamAudioSource {
  final Uint8List wavBytes;

  InMemoryWavAudioSource(this.wavBytes) : super(tag: 'buffer-replay-snapshot');

  @override
  Future<ja.StreamAudioResponse> request([int? start, int? end]) async {
    final rangeStart = start ?? 0;
    final rangeEnd = end ?? wavBytes.length;
    return ja.StreamAudioResponse(
      sourceLength: wavBytes.length,
      contentLength: rangeEnd - rangeStart,
      offset: rangeStart,
      stream: Stream.value(wavBytes.sublist(rangeStart, rangeEnd)),
      contentType: 'audio/wav',
    );
  }
}

/// Production [BufferReplayPlayer]. [load] renders the snapshot to WAV
/// bytes in memory ([renderSnapshotWav]) and hands them to just_audio
/// through [InMemoryWavAudioSource] — no file is ever created on disk,
/// satisfying the "Replay never touches disk" scenario by construction.
///
/// On Android, just_audio's `StreamAudioSource` path doesn't hand
/// [InMemoryWavAudioSource]'s bytes to ExoPlayer directly: it serves them
/// through a local HTTP proxy bound to 127.0.0.1/localhost, and ExoPlayer
/// fetches from that loopback address like any other HTTP source. Android 9+
/// (API 28+) blocks cleartext HTTP by default, including loopback. The fix is in
/// `android/app/src/main/res/xml/network_security_config.xml` (a
/// domain-config cleartext exception scoped to 127.0.0.1/localhost only,
/// base-config otherwise deny-by-default) wired in via
/// `android:networkSecurityConfig` on `<application>` in
/// AndroidManifest.xml. The request never leaves the device, so this doesn't
/// affect the no-network privacy invariant (test/privacy/); it's invisible to
/// that suite because it audits Dart's `dart:io` `HttpClient`, not the
/// Java-side loopback fetch just_audio/ExoPlayer perform underneath.
class JustAudioBufferReplayPlayer implements BufferReplayPlayer {
  final ja.AudioPlayer _player;
  Duration _duration = Duration.zero;

  /// The default player opts out of audio-focus handling entirely.
  /// Capture's `record` plugin holds/re-requests `AUDIOFOCUS_GAIN` for the
  /// active mic — Android permits simultaneous playback and recording, but
  /// just_audio's default `audio_session` integration doesn't know that: it
  /// requests focus on play and, by default, reacts to
  /// `onAudioFocusChange(-1)` (focus lost to the recorder) by pausing
  /// itself. `handleInterruptions: false` stops it reacting to
  /// focus loss; `androidApplyAudioAttributes: false` and
  /// `handleAudioSessionActivation: false` stop it requesting/activating
  /// focus in the first place. Only the default changes here — an injected
  /// [player] (tests) is unaffected.
  JustAudioBufferReplayPlayer({ja.AudioPlayer? player})
      : _player = player ??
            ja.AudioPlayer(
              handleInterruptions: false,
              androidApplyAudioAttributes: false,
              handleAudioSessionActivation: false,
            );

  @override
  Future<void> load({
    required List<int> samples,
    required int sampleRateHz,
  }) async {
    final wavBytes =
        renderSnapshotWav(samples: samples, sampleRateHz: sampleRateHz);
    _duration =
        await _player.setAudioSource(InMemoryWavAudioSource(wavBytes)) ??
            Duration.zero;
  }

  @override
  Future<void> play() => _player.play();

  @override
  Future<void> pause() => _player.pause();

  @override
  Future<void> seek(Duration position) =>
      _player.seek(clampSeekPosition(position, _duration));

  @override
  Stream<Duration> get positionStream => _player.positionStream;

  @override
  Duration get duration => _duration;

  /// Delegates to `AudioPlayer.dispose`, which already guards against a
  /// second call (and against never having successfully loaded), so no
  /// extra bookkeeping is needed here to make this safe to call twice or
  /// after a failed [load].
  @override
  Future<void> dispose() => _player.dispose();
}

/// One entry in [StubBufferReplayPlayer.calls]. A single ordered log
/// (rather than a counter per call kind, as [StubSnippetPlayer] uses)
/// because a widget test needs to assert sequencing across different call
/// kinds — e.g. that a seek preceded a play.
sealed class BufferReplayCall {
  const BufferReplayCall();
}

class LoadCall extends BufferReplayCall {
  final List<int> samples;
  final int sampleRateHz;

  const LoadCall({required this.samples, required this.sampleRateHz});
}

class PlayCall extends BufferReplayCall {
  const PlayCall();
}

class PauseCall extends BufferReplayCall {
  const PauseCall();
}

class SeekCall extends BufferReplayCall {
  final Duration position;

  const SeekCall(this.position);
}

/// Widget-test double: records every [load]/[play]/[pause]/[seek] call, in
/// order, in [calls]; lets the test drive [positionStream] directly via
/// [positionController]; and exposes a plain settable [duration] field —
/// no real audio plugin is registered in the widget-test harness, same
/// reasoning as [StubSnippetPlayer].
class StubBufferReplayPlayer implements BufferReplayPlayer {
  final List<BufferReplayCall> calls = [];

  @override
  Duration duration = Duration.zero;

  final StreamController<Duration> positionController;

  bool disposed = false;

  StubBufferReplayPlayer({StreamController<Duration>? positionController})
      : positionController =
            positionController ?? StreamController<Duration>.broadcast();

  @override
  Future<void> load({
    required List<int> samples,
    required int sampleRateHz,
  }) async {
    calls.add(LoadCall(samples: samples, sampleRateHz: sampleRateHz));
  }

  @override
  Future<void> play() async {
    calls.add(const PlayCall());
  }

  @override
  Future<void> pause() async {
    calls.add(const PauseCall());
  }

  @override
  Future<void> seek(Duration position) async {
    calls.add(SeekCall(position));
  }

  @override
  Stream<Duration> get positionStream => positionController.stream;

  @override
  Future<void> dispose() async {
    disposed = true;
    await positionController.close();
  }
}
