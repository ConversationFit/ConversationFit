/// On-device speech-region detection.
///
/// This module answers one question about a 16 kHz mono PCM WAV: *where in it
/// is someone actually speaking?* The answer — an ordered list of
/// [SpeechRegion]s — is used by [NuiTranscriptionService] to drop
/// review-time whisper segments that fall in non-speech (noise / silence)
/// regions, so ambient lead-in no longer produces hallucinated transcript
/// lines. It replaces the removed energy gate, which could not separate loud
/// ambient noise from speech and overfit to one microphone.
///
/// The detector runs the **Silero VAD v5** model
/// (`assets/models/silero_vad.onnx`, MIT — see the sibling
/// `silero_vad.onnx.PROVENANCE.txt`). Silero is trained to recognise speech by
/// its spectral/temporal structure, so its thresholds are *model-relative
/// speech probabilities in [0, 1]*, NOT audio levels — they need no
/// per-recording or per-microphone tuning, which is the whole reason it
/// replaces the energy gate.
///
/// ## Privacy
///
/// The model is a **bundled Flutter asset**, loaded locally and never
/// downloaded — detection makes no network call. The detector reads only the
/// WAV path handed to it (the same already-decoded, already-sanctioned file
/// the transcription service hands whisper) and **writes nothing** to disk.
/// (`flutter_onnxruntime` extracts the bundled asset to a temp file to hand
/// the native runtime a path — that is an internal read-cache of the app's own
/// asset bytes, not NUI audio, and carries no captured content.)
///
/// ## Host vs device
///
/// The ONNX runtime is a native library, so [SileroSpeechRegionDetector]
/// itself is verified on the device, not on the host VM. Host tests exercise the
/// pure, ONNX-free logic in this file — [readPcm16MonoWav] and
/// [regionsFromProbabilities] — plus the service's overlap-gating against
/// [FakeSpeechRegionDetector].
library;

import 'dart:developer' as developer;
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_onnxruntime/flutter_onnxruntime.dart';

/// A contiguous span of the analysed audio in which speech is present, as
/// audio-relative offsets from the start of the WAV. `start <= end`.
class SpeechRegion {
  final Duration start;
  final Duration end;

  const SpeechRegion({required this.start, required this.end});

  @override
  String toString() =>
      'SpeechRegion(${start.inMilliseconds}ms–${end.inMilliseconds}ms)';

  @override
  bool operator ==(Object other) =>
      other is SpeechRegion && other.start == start && other.end == end;

  @override
  int get hashCode => Object.hash(start, end);
}

/// Detects the speech regions of a 16 kHz mono PCM WAV.
///
/// The single input is the **path** to the WAV the transcription service
/// already produced for whisper (`_prepareWav`) — the detector re-reads that
/// same sanctioned file rather than being handed a fresh buffer, so it
/// introduces no new audio location. Implementations MUST NOT touch the
/// network and MUST NOT write to disk.
abstract class SpeechRegionDetector {
  /// Returns the speech regions of the WAV at [wavPath], ordered by [start]
  /// and non-overlapping. An empty list means *no speech was detected*.
  Future<List<SpeechRegion>> detect(String wavPath);

  /// Releases any long-lived resources. Safe to call more than once.
  Future<void> dispose();
}

// ---------------------------------------------------------------------------
// Silero VAD constants and I/O contract (verified against the bundled model's
// provenance note and Silero's published v5 signature).
// ---------------------------------------------------------------------------

/// Silero VAD v5 operates on exactly this many samples per inference window at
/// 16 kHz (a 32 ms frame). This is a hard model requirement — not a tunable.
const int sileroWindowSamples = 512;

/// Silero VAD v5 prepends this many samples of context (the previous window's
/// last [sileroContextSamples], zeros at the stream start) to each window, so
/// the tensor actually fed to `input` is
/// [sileroContextSamples] + [sileroWindowSamples] = 576 samples. This is
/// mandatory: feeding a bare 512-sample window makes the model output ~0 for
/// ALL audio (verified against the reference implementation), which would drop
/// every segment and empty the transcript.
const int sileroContextSamples = 64;

/// The one sample rate this detector supports. Silero v5's 512-sample window
/// is defined for 16 kHz; the transcription pipeline always produces 16 kHz
/// mono PCM ([micSampleRateHz] / ffmpeg `pcm_s16le` at 16 kHz), so this holds.
const int sileroSampleRateHz = 16000;

/// Asset key of the bundled Silero VAD model (declared in `pubspec.yaml`).
const String sileroModelAsset = 'assets/models/silero_vad.onnx';

/// Silero's LSTM state tensor shape (`[2, 1, 128]`, 256 floats): zeros at the
/// start of a stream, then fed forward from each window's `stateN` output.
const List<int> sileroStateShape = <int>[2, 1, 128];

// --- Post-processing thresholds (model-relative speech PROBABILITIES, not
// --- audio levels — device/microphone-independent). Values are Silero's
// --- documented defaults.

/// A window whose speech probability reaches this starts (or continues) a
/// speech region. Silero's default speech-onset threshold.
const double speechStartThreshold = 0.5;

/// A window must fall below this (hysteresis, `start - 0.15`) before its
/// silence can end a speech region — so a brief dip mid-utterance does not
/// chop a region in two.
const double speechEndThreshold = 0.35;

/// A candidate speech region shorter than this is discarded as a blip.
const Duration minSpeechDuration = Duration(milliseconds: 250);

/// Silence must last at least this long to actually end a speech region; a
/// shorter gap is absorbed into the ongoing region.
const Duration minSilenceDuration = Duration(milliseconds: 100);

/// Each detected region is padded by this much on both ends so a word's on/off
/// transients are not clipped. After padding, touching regions are merged.
const Duration speechPadDuration = Duration(milliseconds: 30);

/// Production [SpeechRegionDetector]: runs Silero VAD v5 over the WAV via
/// `flutter_onnxruntime`.
///
/// ## ONNX I/O (Silero VAD v5, `silero_vad.onnx`)
///
/// Per window the session is run with three inputs and yields two outputs:
///
/// | name    | dir | dtype   | shape         | meaning                          |
/// |---------|-----|---------|---------------|----------------------------------|
/// | `input` | in  | float32 | `[1, 576]`    | 64-sample context + 512 window   |
/// | `state` | in  | float32 | `[2, 1, 128]` | carried LSTM state (zeros first) |
/// | `sr`    | in  | int64   | `[1]`         | sample rate = 16000              |
/// | `output`| out | float32 | `[1, 1]`      | speech probability in [0, 1]     |
/// | `stateN`| out | float32 | `[2, 1, 128]` | next window's `state`            |
///
/// The `input` is the 512-sample window prefixed with the previous window's
/// last 64 samples ([sileroContextSamples]) — required, or every probability
/// comes back ~0.
///
/// The session is opened from the bundled asset, run over every 512-sample
/// chunk (the final partial chunk zero-padded) carrying `state`/`stateN`
/// forward, and **closed on every exit path** — so the model is a per-detect
/// resource, and [dispose] has nothing long-lived to release.
class SileroSpeechRegionDetector implements SpeechRegionDetector {
  /// Injectable ONNX runtime handle (defaults to the real one); present so a
  /// device/integration harness can substitute a stub if ever needed. Host
  /// tests never construct this class (it needs the native runtime).
  final OnnxRuntime _runtime;

  SileroSpeechRegionDetector({OnnxRuntime? runtime})
      : _runtime = runtime ?? OnnxRuntime();

  @override
  Future<List<SpeechRegion>> detect(String wavPath) async {
    final pcm = readPcm16MonoWav(await File(wavPath).readAsBytes());
    if (pcm.sampleRate != sileroSampleRateHz) {
      // The pipeline always hands us 16 kHz mono; anything else would make the
      // 512-sample window (and therefore every region offset) wrong. Surface
      // it so the service degrades gracefully to un-gated transcription.
      throw StateError(
        'Silero VAD requires ${sileroSampleRateHz}Hz mono PCM, '
        'got ${pcm.sampleRate}Hz.',
      );
    }

    final session = await _runtime.createSessionFromAsset(sileroModelAsset);
    try {
      final probabilities = await _runProbabilities(session, pcm.samples);
      return regionsFromProbabilities(
        probabilities,
        sampleRate: sileroSampleRateHz,
      );
    } finally {
      await session.close();
    }
  }

  /// Slides Silero over [samples] in 512-sample windows, carrying the LSTM
  /// state forward, and returns one speech probability per window.
  Future<List<double>> _runProbabilities(
    OrtSession session,
    Float32List samples,
  ) async {
    final probabilities = <double>[];
    var state = Float32List(sileroStateShape.reduce((a, b) => a * b));

    // `sr` is constant across every window, so build it once and reuse it —
    // ~90 s of audio is ~2800 windows, and each `flutter_onnxruntime` tensor
    // op is a platform-channel round-trip, so not re-creating `sr` per window
    // removes thousands of them.
    final srTensor =
        await OrtValue.fromList(Int64List.fromList([sileroSampleRateHz]), [1]);
    // Silero v5 requires each window prefixed with the previous window's last
    // [sileroContextSamples] samples (zeros at the stream start), so `input`
    // is 576 samples, not 512 — see [sileroContextSamples].
    var context = Float32List(sileroContextSamples);
    const inputSamples = sileroContextSamples + sileroWindowSamples;
    try {
      for (var offset = 0;
          offset < samples.length;
          offset += sileroWindowSamples) {
        final window = Float32List(sileroWindowSamples);
        final take = math.min(sileroWindowSamples, samples.length - offset);
        window.setRange(0, take, samples, offset); // remainder stays zero-padded

        final input = Float32List(inputSamples)
          ..setRange(0, sileroContextSamples, context)
          ..setRange(sileroContextSamples, inputSamples, window);
        // The next window's context is this window's last 64 samples.
        context = Float32List.fromList(
            window.sublist(sileroWindowSamples - sileroContextSamples));

        final inputTensor = await OrtValue.fromList(input, [1, inputSamples]);
        final stateTensor = await OrtValue.fromList(state, sileroStateShape);

        final outputs = await session.run({
          'input': inputTensor,
          'state': stateTensor,
          'sr': srTensor,
        });

        // Prefer the documented names; fall back to output order (prob, state)
        // if a re-exported model labels them differently.
        final probValue =
            outputs['output'] ?? outputs[session.outputNames.first]!;
        final stateValue =
            outputs['stateN'] ?? outputs[session.outputNames.last]!;

        final prob = (await probValue.asFlattenedList()).cast<num>().first;
        probabilities.add(prob.toDouble());
        state = Float32List.fromList(
          (await stateValue.asFlattenedList())
              .cast<num>()
              .map((e) => e.toDouble())
              .toList(growable: false),
        );

        await inputTensor.dispose();
        await stateTensor.dispose();
        for (final value in outputs.values) {
          await value.dispose();
        }
      }
    } finally {
      await srTensor.dispose();
    }
    return probabilities;
  }

  @override
  Future<void> dispose() async {
    // The ONNX session is a per-[detect] resource, closed in that method's
    // `finally`; nothing long-lived is held here. Present for interface
    // symmetry and so a future caching impl can hook teardown.
  }
}

/// Test double: returns a caller-provided [regions] list and records the
/// [wavPath] it was asked to analyse. Used by host tests (the real Silero
/// impl runs only on-device).
class FakeSpeechRegionDetector implements SpeechRegionDetector {
  /// The regions every [detect] call returns.
  final List<SpeechRegion> regions;

  /// Every [wavPath] passed to [detect], in call order.
  final List<String> seenWavPaths = <String>[];

  bool disposed = false;

  FakeSpeechRegionDetector(this.regions);

  @override
  Future<List<SpeechRegion>> detect(String wavPath) async {
    seenWavPaths.add(wavPath);
    return regions;
  }

  @override
  Future<void> dispose() async {
    disposed = true;
  }
}

/// A [SpeechRegionDetector] whose [detect] always throws, for exercising the
/// service's graceful-degrade path (a VAD failure must never fail
/// transcription).
class ThrowingSpeechRegionDetector implements SpeechRegionDetector {
  final Object error;

  ThrowingSpeechRegionDetector([this.error = 'VAD unavailable']);

  @override
  Future<List<SpeechRegion>> detect(String wavPath) async => throw error;

  @override
  Future<void> dispose() async {}
}

// ---------------------------------------------------------------------------
// Pure, ONNX-free logic — host-testable.
// ---------------------------------------------------------------------------

/// Reads a minimal 16-bit PCM `RIFF/WAVE` file into normalised mono samples.
///
/// Parses the RIFF chunk list (skipping any non-`fmt `/`data` chunks such as
/// `LIST`, `fact`, honouring the word-alignment padding byte), reads the
/// `data` chunk as signed 16-bit little-endian PCM, down-mixes to mono by
/// taking the first channel, and normalises each sample to a `double` in
/// `[-1, 1]` (dividing by 32768). Returns the mono [samples] and the file's
/// [sampleRate].
///
/// Throws [FormatException] if the file is not a 16-bit PCM WAVE. This is the
/// exact inverse of `buildPcm16WavBytes` for a mono file, and round-trips with
/// it in tests.
({Float32List samples, int sampleRate}) readPcm16MonoWav(Uint8List bytes) {
  final data = ByteData.sublistView(bytes);
  String tag(int at) => String.fromCharCodes(bytes, at, at + 4);

  if (bytes.length < 12 || tag(0) != 'RIFF' || tag(8) != 'WAVE') {
    throw const FormatException('Not a RIFF/WAVE file');
  }

  var channels = 1;
  var sampleRate = 0;
  var bitsPerSample = 0;
  Float32List? samples;

  var offset = 12;
  while (offset + 8 <= bytes.length) {
    final id = tag(offset);
    final size = data.getUint32(offset + 4, Endian.little);
    final body = offset + 8;

    if (id == 'fmt ') {
      // audioFormat @0 (u16) · channels @2 (u16) · sampleRate @4 (u32) ·
      // byteRate @8 (u32) · blockAlign @12 (u16) · bitsPerSample @14 (u16)
      channels = data.getUint16(body + 2, Endian.little);
      sampleRate = data.getUint32(body + 4, Endian.little);
      bitsPerSample = data.getUint16(body + 14, Endian.little);
    } else if (id == 'data') {
      final end = math.min(body + size, bytes.length);
      final frameCount = ((end - body) ~/ 2) ~/ (channels < 1 ? 1 : channels);
      final ch = channels < 1 ? 1 : channels;
      final out = Float32List(frameCount);
      // Read Int16 by hand (not Int16List.sublistView) so an odd byte offset
      // can never trip a typed-list alignment error.
      for (var i = 0; i < frameCount; i++) {
        final sample = data.getInt16(body + (i * ch) * 2, Endian.little);
        out[i] = sample / 32768.0;
      }
      samples = out;
    }

    // Chunks are word-aligned: an odd size carries a trailing pad byte.
    offset = body + size + (size & 1);
  }

  if (bitsPerSample != 16) {
    throw FormatException('Only 16-bit PCM WAV is supported (got '
        '$bitsPerSample-bit)');
  }
  if (samples == null) {
    throw const FormatException('WAV has no data chunk');
  }
  return (samples: samples, sampleRate: sampleRate);
}

/// Converts per-window Silero speech [probabilities] into merged
/// [SpeechRegion]s using Silero's standard post-processing.
///
/// The probabilities are one-per-512-sample-window, in order. The algorithm:
///
/// 1. **Hysteresis trigger.** A window `>= [startThreshold]` opens a region; a
///    region stays open until speech falls `< [endThreshold]` (`start - 0.15`)
///    *and* that silence lasts at least [minSilence] — so a momentary dip
///    inside an utterance never splits it.
/// 2. **Min speech.** A raw region shorter than [minSpeech] is dropped as a
///    blip.
/// 3. **Pad + merge.** Each surviving region is padded by [pad] on both ends
///    (clamped to the audio) and any regions that then touch/overlap are
///    merged.
///
/// This is a clean re-statement of Silero's `get_speech_timestamps`; the
/// pad-then-merge (rather than Silero's split-the-silence padding) is simpler
/// and only ever *more* inclusive, so it never drops speech the reference
/// keeps — the right bias when the downstream use is "don't delete real
/// speech, only clear non-speech".
///
/// Pure and ONNX-free, so it is unit-tested directly. Offsets derive from the
/// window index (`window i` starts at sample `i * [windowSamples]`).
List<SpeechRegion> regionsFromProbabilities(
  List<double> probabilities, {
  int sampleRate = sileroSampleRateHz,
  int windowSamples = sileroWindowSamples,
  double startThreshold = speechStartThreshold,
  double endThreshold = speechEndThreshold,
  Duration minSpeech = minSpeechDuration,
  Duration minSilence = minSilenceDuration,
  Duration pad = speechPadDuration,
}) {
  final windowCount = probabilities.length;
  if (windowCount == 0) return const <SpeechRegion>[];

  int samplesOf(Duration d) => d.inMilliseconds * sampleRate ~/ 1000;
  final minSpeechSamples = samplesOf(minSpeech);
  final minSilenceSamples = samplesOf(minSilence);
  final padSamples = samplesOf(pad);
  final totalSamples = windowCount * windowSamples;

  // --- Pass 1: hysteresis trigger → raw [start, end) sample spans.
  final rawStarts = <int>[];
  final rawEnds = <int>[];
  var triggered = false;
  var currentStart = 0;
  int? silenceStart; // first window position of the pending trailing silence

  for (var i = 0; i < windowCount; i++) {
    final prob = probabilities[i];
    final pos = i * windowSamples;

    if (prob >= startThreshold) {
      silenceStart = null; // speech resumed → cancel any pending silence
      if (!triggered) {
        triggered = true;
        currentStart = pos;
      }
    } else if (triggered && prob < endThreshold) {
      silenceStart ??= pos;
      if (pos - silenceStart >= minSilenceSamples) {
        // Silence has lasted long enough — close the region at its onset.
        if (silenceStart - currentStart >= minSpeechSamples) {
          rawStarts.add(currentStart);
          rawEnds.add(silenceStart);
        }
        triggered = false;
        silenceStart = null;
      }
    }
    // Between the thresholds while triggered: ambiguous — keep the region open
    // and leave any pending silenceStart intact.
  }
  // Close a region still open at end-of-audio.
  if (triggered && totalSamples - currentStart >= minSpeechSamples) {
    rawStarts.add(currentStart);
    rawEnds.add(totalSamples);
  }

  // --- Pass 2: pad each span, clamp to the audio, merge touching/overlapping.
  final regions = <SpeechRegion>[];
  var mergeStart = 0;
  var mergeEnd = -1;
  for (var i = 0; i < rawStarts.length; i++) {
    final start = math.max(0, rawStarts[i] - padSamples);
    final end = math.min(totalSamples, rawEnds[i] + padSamples);
    if (mergeEnd >= 0 && start <= mergeEnd) {
      mergeEnd = math.max(mergeEnd, end); // overlaps the open merge → extend
    } else {
      if (mergeEnd >= 0) {
        regions.add(_regionOf(mergeStart, mergeEnd, sampleRate));
      }
      mergeStart = start;
      mergeEnd = end;
    }
  }
  if (mergeEnd >= 0) {
    regions.add(_regionOf(mergeStart, mergeEnd, sampleRate));
  }
  return regions;
}

SpeechRegion _regionOf(int startSample, int endSample, int sampleRate) =>
    SpeechRegion(
      start: _samplesToDuration(startSample, sampleRate),
      end: _samplesToDuration(endSample, sampleRate),
    );

Duration _samplesToDuration(int samples, int sampleRate) =>
    Duration(microseconds: (samples * 1000000 / sampleRate).round());

/// Log tag for the graceful-degrade message the transcription service emits
/// when detection fails. Exposed so tests can reference it if needed.
void logSpeechRegionDetectionFailure(Object error, StackTrace stack) {
  developer.log(
    'Speech-region detection failed; transcribing without VAD gating.',
    name: 'SpeechRegionDetector',
    error: error,
    stackTrace: stack,
  );
}
