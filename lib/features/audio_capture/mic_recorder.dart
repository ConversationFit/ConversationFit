import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:record/record.dart';

import 'audio_buffer.dart';
import 'mic_route.dart';
import 'ring_buffer.dart';
import 'snippet_extractor.dart';
import 'test_audio_source.dart';

const int micSampleRateHz = 16000;
const int micChannels = 1;

/// Lifecycle contract for whatever feeds the rolling RAM buffer. The
/// production implementation is [MicRecorder]; tests substitute a fake
/// that doesn't touch the platform channel.
abstract class RecordingSource implements AudioBuffer {
  bool get isRecording;
  Future<void> start();
  Future<void> stop();
  Future<void> dispose();
}

/// Capability some [RecordingSource]s expose: reading a bounded PCM span
/// back from the newest buffered sample, independent of `latestSnippet()`'s
/// STT/SLM-sized window. NUI bundle capture reads the buffer through this,
/// not through `latestSnippet()`. [MicRecorder]
/// implements it by delegating to its [RingBuffer]; a test double with no
/// buffer to read simply doesn't implement it, and callers (the engine's
/// auto-trigger hook) treat that as "no span available" via an `is` check.
abstract class SpanReadableSource {
  SpanRead? readSpan({
    required Duration offsetFromNewest,
    required Duration length,
  });
}

/// Capability a [RecordingSource] may expose: how long it has been since the
/// stream last delivered PCM.
///
/// Stream state flags are not enough to tell whether a mic is alive: a stream
/// can stop delivering data without reporting an error or closing. An open PCM
/// stream delivers bytes even during silence, so data freshness detects this
/// failure mode.
///
/// Same shape as [SpanReadableSource]: an unrelated capability interface a
/// concrete recorder may or may not implement, checked with `is` at the call
/// site, so a test double with no clock simply doesn't implement it and the
/// caller reads that as "no freshness signal available".
abstract class FreshnessReportingSource {
  /// When PCM last reached the buffer, or null when nothing is streaming.
  DateTime? get lastBytesAt;

  /// Whether more than [threshold] has passed since the last delivery. The
  /// threshold is the CALLER's policy (see
  /// `DetectionEngine.maxSilentStreamGap`); this reports, it does not decide.
  bool isStale({required Duration threshold});
}

/// Capability a [RecordingSource] may expose: recording from a chosen
/// microphone. Checked with `is` at
/// the call site, like [SpanReadableSource].
abstract class MicInputSource {
  /// Sets the microphone the next [RecordingSource.start] opens.
  void useInput(MicChoice choice);

  /// Moves a running stream to [choice] without clearing the buffer.
  Future<void> switchInput(MicChoice choice);
}

/// Capability a [RecordingSource] may expose: a Bluetooth microphone whose
/// stream delivers bytes that are all exactly zero. Such a route is open but
/// carries no audio (the device never sent its microphone), which the
/// freshness watchdog cannot see because bytes keep arriving. A real
/// microphone never holds every sample at 0 for seconds, so the run of
/// zeros is unambiguous. Checked with `is` at the call site.
abstract class NoAudioReportingSource {
  /// Called once per opened stream when a Bluetooth input has delivered
  /// [MicRecorder.noAudioAfter] of samples that are all exactly zero.
  set onNoAudio(void Function()? callback);
}

class MicRecorder
    implements
        RecordingSource,
        SpanReadableSource,
        FreshnessReportingSource,
        MicInputSource,
        NoAudioReportingSource {
  /// How much all-zero audio from a Bluetooth input counts as "no audio".
  static const Duration noAudioAfter = Duration(seconds: 3);

  final RingBuffer _buffer;
  final AudioRecorder _recorder;

  /// Dev-only test audio source; null
  /// means the microphone is the only source.
  final TestInputProbe? _testInput;

  /// Whether the current stream is the test file, not a microphone.
  bool _testInputInUse = false;
  bool _testInputChosen = false;
  RecordConfig _config;
  final Duration _snippetWindow;

  /// Clock seam for the byte-freshness watchdog, so a test can advance time
  /// instead of sleeping through a threshold. Same pattern as
  /// `ComprehensionDispatcher`'s and `DetectionEngine`'s.
  final DateTime Function() _now;

  StreamSubscription<Uint8List>? _sub;
  bool _started = false;

  /// Whether the input opened by the next [start] is a Bluetooth route.
  bool _bluetoothInput = false;

  /// Zero samples the current stream delivered before its first non-zero
  /// one; null once it delivered audio or reported no audio.
  int? _zeroRun;

  @override
  void Function()? onNoAudio;

  /// When PCM last arrived, or null while nothing is streaming. Stamped by
  /// [start] as well as [_onBytes], so a stream that has only just opened is
  /// never mistaken for one that has stopped delivering.
  DateTime? _lastBytesAt;

  MicRecorder({
    required RingBuffer buffer,
    AudioRecorder? recorder,
    // Settings-driven by `chunkWindowSeconds`; defaults to the STT snippet window.
    Duration snippetWindow = defaultSnippetWindow,
    DateTime Function()? now,
    TestInputProbe? testInput,
  })  : _buffer = buffer,
        _testInput = testInput,
        _recorder = recorder ?? AudioRecorder(),
        _snippetWindow = snippetWindow,
        _now = now ?? DateTime.now,
        // The record configuration and why each value is what it is:
        // `recordConfigFor` in mic_route.dart. Audio focus stays off because
        // the plugin default pauses capture on any focus loss and never
        // resumes, and the phone microphone uses VOICE_RECOGNITION for
        // capture alongside playback.
        _config = recordConfigFor(MicChoice.phone) {
    if (buffer.sampleRateHz != micSampleRateHz) {
      throw ArgumentError(
        'buffer.sampleRateHz=${buffer.sampleRateHz} must equal '
        'micSampleRateHz=$micSampleRateHz',
      );
    }
  }

  /// Whether a LIVE mic stream is currently feeding the buffer, not merely
  /// whether [start] was once called. Cleared by [stop] and by the stream
  /// itself dying (see [_onStreamError] / [_onStreamDone]), so a caller that
  /// asks "am I still recording?" gets the truth rather than the last
  /// intention.
  ///
  /// Necessary but NOT sufficient: this reflects stream state events, and the
  /// second freeze mode fires none of them. Pair it with [isStale].
  @override
  bool get isRecording => _started;

  @override
  DateTime? get lastBytesAt => _lastBytesAt;

  @override
  bool isStale({required Duration threshold}) {
    final last = _lastBytesAt;
    // Nothing is streaming, so there is no staleness to claim; [isRecording]
    // is the signal that covers this case.
    if (last == null) return false;
    return _now().difference(last) > threshold;
  }

  /// The ring buffer's configured capacity, as a duration — the rolling
  /// window this recorder was built with. Used by engine-construction tests.
  Duration get bufferWindow =>
      Duration(milliseconds: (_buffer.capacity * 1000) ~/ _buffer.sampleRateHz);

  /// The snippet window this recorder extracts in [latestSnippet].
  /// Introspection seam.
  Duration get snippetWindow => _snippetWindow;

  /// Begins streaming microphone PCM into the buffer. Caller is responsible
  /// for verifying microphone permission first (see [MicPermission]); this
  /// method only checks the recorder's own `hasPermission()` and throws if
  /// the platform reports no permission, so a permission gate at the call
  /// site can fail loud.
  ///
  /// Also the RE-start path after a stream death: [_started] is false by then,
  /// so this runs in full rather than short-circuiting, and the caller gets a
  /// fresh stream.
  @override
  Future<void> start() async {
    if (_started) return;
    // A stream that died on its own leaves its subscription attached. Let it
    // go before opening a new one, so this recorder abandons the old stream
    // itself rather than trusting the plugin to have torn it down: a stale
    // listener still wired to [_onBytes] and [_onStreamDone] can push into
    // the same buffer as the new stream, and can clear [_started] behind a
    // stream that is perfectly healthy.
    await _sub?.cancel();
    _sub = null;
    if (!await _recorder.hasPermission()) {
      throw StateError('mic permission not granted');
    }
    // The test file replaces the microphone stream only when the router chose
    // it (`useInput(MicChoice.testInput)`), which already checked both
    // activation conditions; everything downstream is unchanged.
    final feed = _testInputChosen ? await _testInput?.open() : null;
    _testInputInUse = feed != null;
    final stream = feed?.stream() ?? await _recorder.startStream(_config);
    _sub = stream.listen(
      _onBytes,
      onError: _onStreamError,
      onDone: _onStreamDone,
    );
    // Start the freshness clock at the moment the stream opens, so the
    // watchdog measures from "the stream was alive here" rather than from a
    // previous session's last byte, and a fresh stream is never instantly
    // stale. This is also what makes a restart clear staleness.
    _lastBytesAt = _now();
    _zeroRun = _bluetoothInput && feed == null ? 0 : null;
    _started = true;
  }

  /// The configuration the next stream opens with. Test seam.
  RecordConfig get config => _config;

  @override
  void useInput(MicChoice choice) {
    _testInputChosen = choice.kind == MicKind.testInput;
    if (_testInputChosen) {
      _bluetoothInput = false;
      return;
    }
    _config = recordConfigFor(choice);
    _bluetoothInput = choice.usesBluetooth;
  }

  /// Unlike the dead-stream restart (stop, then start), this keeps the ring
  /// buffer: the audio before the switch is still the session's audio, and
  /// the judged windows stay contiguous apart from the switch gap.
  @override
  Future<void> switchInput(MicChoice choice) async {
    final wasTest = _testInputInUse;
    useInput(choice);
    // The file is not a route: moving to or from it never restarts the
    // stream (a restart would replay the file from its start).
    if (_testInputChosen || wasTest) return;
    if (!_started && _sub == null) return;
    await _sub?.cancel();
    _sub = null;
    _started = false;
    await _recorder.stop();
    await start();
  }

  /// The stream reported an error. Marking the recorder dead lets the caller
  /// detect the failure instead of continuing to read stale buffer data.
  void _onStreamError(Object e, StackTrace s) {
    _started = false;
    debugPrint('MicRecorder: mic stream error, capture is no longer '
        'recording: $e\n$s');
  }

  /// The stream closed cleanly without anyone asking it to. This is the case
  /// that had no handler at all, so [_started] stayed true forever and
  /// [isRecording] lied for the rest of the session. A deliberate [stop]
  /// cancels the subscription first, so this never fires for one of those.
  void _onStreamDone() {
    _started = false;
    debugPrint('MicRecorder: mic stream closed, capture is no longer '
        'recording');
  }

  /// Stops the stream, releases the recorder, and zeroes the buffer. The
  /// spec ("Buffer cleared on stop") requires release within 500 ms; the
  /// `record` plugin's `stop()` completes well under that on every platform
  /// it supports.
  ///
  /// Guarded on "is there anything to tear down", not on [_started]: a stream
  /// that died on its own already cleared [_started] while leaving the
  /// platform recorder open and the last window of audio in the buffer, and
  /// an `!_started` guard would have skipped the release and the clear for
  /// exactly the session that most needs them.
  @override
  Future<void> stop() async {
    if (!_started && _sub == null) return;
    await _sub?.cancel();
    _sub = null;
    if (!_testInputInUse) await _recorder.stop();
    _testInputInUse = false;
    _buffer.clear();
    _lastBytesAt = null;
    _started = false;
  }

  @override
  Future<void> dispose() async {
    await stop();
    await _recorder.dispose();
  }

  void _onBytes(Uint8List bytes) {
    _lastBytesAt = _now();
    final samples = pcm16leBytesToSamples(bytes).toList(growable: false);
    _buffer.push(samples);
    final run = _zeroRun;
    if (run == null) return;
    if (samples.any((v) => v != 0)) {
      _zeroRun = null;
      return;
    }
    final next = run + samples.length;
    if (next * 1000 < noAudioAfter.inMilliseconds * micSampleRateHz) {
      _zeroRun = next;
      return;
    }
    _zeroRun = null;
    debugPrint('MicRecorder: the Bluetooth input delivers only zeros');
    onNoAudio?.call();
  }

  /// [length] defaults to the configured [snippetWindow]. A longer request is
  /// served from the ring buffer and is naturally clamped by
  /// [extractSnippet], which returns whatever the buffer holds when it holds
  /// less than was asked for.
  /// A non-positive request falls back to the configured window rather than
  /// throwing: the caller's arithmetic being briefly degenerate is not a
  /// reason to end a detection cycle.
  @override
  Future<AudioSnippet> latestSnippet({Duration? length}) async {
    final wanted =
        (length == null || length <= Duration.zero) ? _snippetWindow : length;
    return extractSnippet(_buffer, length: wanted);
  }

  /// Passthrough to the underlying [RingBuffer]'s span read —
  /// the NUI bundle writer's only path to PCM outside
  /// `latestSnippet()`'s STT-sized window.
  @override
  SpanRead readSpan({
    required Duration offsetFromNewest,
    required Duration length,
  }) =>
      _buffer.readSpan(offsetFromNewest: offsetFromNewest, length: length);
}

/// Decodes a chunk of little-endian signed 16-bit PCM bytes into samples.
/// Trailing odd byte (incomplete sample) is dropped — that pattern only
/// shows up on an abrupt mid-sample disconnect and the next chunk picks up
/// at the next sample boundary anyway.
Iterable<int> pcm16leBytesToSamples(Uint8List bytes) sync* {
  final view = ByteData.sublistView(bytes);
  final end = bytes.length & ~1;
  for (var i = 0; i < end; i += 2) {
    yield view.getInt16(i, Endian.little);
  }
}
