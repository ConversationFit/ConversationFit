import 'dart:io' show Platform;
import 'dart:math' show min;

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:whisper_ggml/whisper_ggml.dart';

import '../audio_capture/audio_buffer.dart';
import 'stt_config.dart';
import 'stt_engine.dart';
import 'stt_inbox.dart';
import 'stt_model_store.dart';
import 'stt_serial.dart';
import 'wav_writer.dart';

/// Function signature for the lowest-level call into `whisper_ggml`.
/// Returns the transcript string, or null if the runtime reports a load
/// or inference failure. Tests inject a fake; production binds to
/// [WhisperController.transcribe].
typedef WhisperTranscribeCall = Future<String?> Function({
  required WhisperModel model,
  required String audioPath,
  required String language,
});

/// Function signature for the segment-timestamped low-level call into
/// `whisper_ggml`. Returns the audio-relative segments, or null
/// if the runtime reports a load or inference failure (mirroring
/// [WhisperTranscribeCall]'s null contract — [WhisperSttEngine.transcribeWavFile]
/// turns a null into a [StateError]). Tests inject a fake; production binds to
/// [_defaultSegments], which calls the underlying [Whisper] class directly
/// because [WhisperController] hardcodes `isNoTimestamps: true` and so never
/// yields segments.
typedef WhisperSegmentsCall = Future<List<SttSegment>?> Function({
  required WhisperModel model,
  required String audioPath,
  required String language,
  required int threads,
});

/// Production [SttEngine]: transcribes via `whisper_ggml`. Bridges the
/// in-RAM PCM snippet to the file-based wrapper by staging a single
/// WAV file in the privacy-test-allowlisted inbox directory, calling
/// transcribe, and clearing the inbox before return.
///
/// Every whisper invocation this engine makes — both [transcribe] and the
/// segment path [transcribeWavFile] — runs on the shared [SttSerialChain]
/// so no two whisper runs overlap process-wide and the inbox
/// sweep ([SttInbox.clearAll], also on the chain) can never unlink a
/// concurrently staged transcription input. [transcribe]'s own `finally`
/// cleanup calls `clearAll` from *inside* the chain; the chain's reentrancy
/// runs that cleanup inline rather than deadlocking on the tail this call
/// still holds (see [SttSerialChain] doc). For the reentrancy to apply, this
/// engine and its [SttInbox] must share one chain instance — in production
/// both default to [SttSerialChain.shared]; tests inject one fresh chain into
/// both.
class WhisperSttEngine implements SttEngine {
  final SttModelSpec _spec;
  final SttModelStore _store;
  final SttInbox _inbox;
  final WhisperTranscribeCall _transcribe;
  final WhisperSegmentsCall _segments;
  final SttSerialChain _chain;
  final String _language;

  bool _modelReady = false;

  /// The model specification this engine transcribes with. Used to verify
  /// that the settings-derived variant reached the engine.
  SttModelSpec get spec => _spec;

  /// [language] defaults to `'auto'`, whisper.cpp's language-auto-detect
  /// token (confirmed against the `whisper_ggml` package: its own README
  /// documents `"auto"` for auto-detect, its bundled example passes
  /// `lang: 'auto'`, and the native `whisper.cpp` request handler this
  /// value ultimately reaches — `TranscribeRequest.language` →
  /// `TranscribeRequestDto.language` → the request JSON's `"language"`
  /// field → `android/src/whisper/main.cpp`'s `params.language` →
  /// `whisper_full_params.language` — special-cases exactly the string
  /// `"auto"` to run `whisper_lang_auto_detect_with_state` instead of
  /// pinning a language). whisper-tiny and Gemma-4-E2B are both
  /// multilingual, so the pipeline no longer assumes German speech; a
  /// caller may still inject a specific code (e.g. `'de'`) to pin
  /// detection when the spoken language is known ahead of time — tests do
  /// this to keep fakes deterministic.
  WhisperSttEngine({
    required SttModelSpec spec,
    required SttModelStore store,
    required SttInbox inbox,
    WhisperTranscribeCall? transcribe,
    WhisperSegmentsCall? segments,
    SttSerialChain? chain,
    String language = 'auto',
  })  : _spec = spec,
        _store = store,
        _inbox = inbox,
        _transcribe = transcribe ?? _defaultTranscribe,
        _segments = segments ?? _defaultSegments,
        _chain = chain ?? SttSerialChain.shared,
        _language = language;

  /// Stage the model on disk so the first [transcribe] call doesn't pay
  /// the staging cost mid-pipeline. Idempotent. Throws
  /// [MissingSttModelException] (or the underlying source error) if the
  /// model can't be obtained.
  ///
  /// [onDownload] hears the model download's progress when staging has to
  /// download it (see [SttModelStore.ensureStaged]).
  Future<void> warmUp(
      {void Function(int received, int? total)? onDownload}) async {
    if (_modelReady) return;
    await _store.ensureStaged(_spec, onDownload: onDownload);
    _modelReady = true;
  }

  @override
  Future<SttResult> transcribe(AudioSnippet snippet) {
    return _chain.run(() => _transcribeLocked(snippet));
  }

  /// The actual snippet-transcription body — only ever entered through
  /// [transcribe]'s [SttSerialChain.run] call, so it never overlaps with
  /// another whisper invocation. Behaviour is otherwise unchanged from the
  /// pre-chain implementation, including the `finally` inbox cleanup: that
  /// `clearAll` re-enters the chain from inside this work item and, by the
  /// chain's reentrancy rule, runs inline instead of deadlocking.
  Future<SttResult> _transcribeLocked(AudioSnippet snippet) async {
    await warmUp();
    final wav = buildPcm16WavBytes(
      samples: snippet.samples,
      sampleRateHz: snippet.sampleRateHz,
    );
    final audioPath = await _inbox.stageWav(wav);

    final start = DateTime.now();
    try {
      final text = await _transcribe(
        model: _spec.model,
        audioPath: audioPath,
        language: _language,
      );
      final elapsed = DateTime.now().difference(start);
      if (text == null) {
        throw StateError(
          'whisper_ggml returned null for "$audioPath" — model file '
          'missing or runtime error; see debug log',
        );
      }
      return SttResult(
        transcript: text.trim(),
        latencyMs: elapsed.inMilliseconds,
      );
    } finally {
      // Unlink the staged WAV and any sibling whisper_ggml/ffmpeg
      // output, on every exit path — success, error, or timeout.
      await _inbox.clearAll();
    }
  }

  /// Transcribes a 16 kHz mono PCM WAV file at [wavPath] into ordered,
  /// audio-relative segments. Unlike [transcribe] this does not
  /// stage or unlink any inbox file — the WAV is caller-managed (the review
  /// transcription service owns decode → transcribe → unlink as one unit) —
  /// but it still runs inside the shared [SttSerialChain] so it can never
  /// overlap a capture-cycle snippet transcription.
  ///
  /// Throws [StateError] if the low-level call reports a runtime failure
  /// (null return), or if whisper produced text but omitted segment
  /// timestamps (which cannot be sized into a segment — see [_defaultSegments]).
  ///
  /// [threads] is the whisper thread count of this call; null means
  /// [whisperThreads].
  Future<List<SttSegment>> transcribeWavFile(String wavPath, {int? threads}) {
    return _chain.run(() async {
      await warmUp();
      final segments = await _segments(
        model: _spec.model,
        audioPath: wavPath,
        language: _language,
        threads: threads ?? whisperThreads,
      );
      if (segments == null) {
        throw StateError(
          'whisper_ggml returned null for "$wavPath" — model file '
          'missing or runtime error; see debug log',
        );
      }
      return segments;
    });
  }
}

final WhisperController _sharedController = WhisperController();

Future<String?> _defaultTranscribe({
  required WhisperModel model,
  required String audioPath,
  required String language,
}) async {
  final result = await _sharedController.transcribe(
    model: model,
    audioPath: audioPath,
    lang: language,
    threads: whisperThreads,
  );
  return result?.transcription.text;
}

/// Production segment path. Calls [Whisper.transcribe] *directly* (not via
/// [WhisperController], which hardcodes `isNoTimestamps: true`) with
/// `isNoTimestamps: false` so the response carries `from_ts`/`to_ts` per
/// segment. The model path is the same staged slot [SttModelStore] and
/// [WhisperController] both use — `<modelDir>/ggml-<model>.bin` — so the file
/// [WhisperSttEngine.warmUp] stages is exactly the one read here.
///
/// The package already parses `from_ts`/`to_ts` (10 ms ticks) into
/// [Duration]s on [WhisperTranscribeSegment]; we carry those straight into
/// [SttSegment], preserving order.
///
/// `response.segments == null` means whisper returned no timestamped
/// segments: if the recognized text is empty this is an empty transcription
/// (empty list); if there *is* text we cannot manufacture a segment window
/// (its true duration is unknown), so we fail loud with a [StateError] rather
/// than emit a misaligned `0 → ?` segment.
/// Threads for a whisper run: the target SoC is 4 big + 4 little cores and
/// ggml splits work evenly, so more than 4 threads lands on little cores and
/// slows the run (about 170 s vs 95 s per window at 6 vs 4).
final int whisperThreads = min(4, Platform.numberOfProcessors);

/// The request sent to whisper for [audioPath]; public for the test that
/// pins the thread count.
@visibleForTesting
TranscribeRequest buildTranscribeRequest(
        String audioPath, String language, {int? threads}) =>
    TranscribeRequest(
      audio: audioPath,
      language: language,
      threads: threads ?? whisperThreads,
      isTranslate: false,
      isNoTimestamps: false,
      splitOnWord: false,
      diarize: false,
      isRealtime: false,
    );

Future<List<SttSegment>?> _defaultSegments({
  required WhisperModel model,
  required String audioPath,
  required String language,
  required int threads,
}) async {
  final modelDir = await WhisperController.getModelDir();
  final modelPath = '$modelDir/ggml-${model.modelName}.bin';
  final whisper = Whisper(model: model);
  final response = await whisper.transcribe(
    transcribeRequest: buildTranscribeRequest(audioPath, language, threads: threads),
    modelPath: modelPath,
  );
  final segments = response.segments;
  if (segments == null) {
    if (response.text.trim().isEmpty) return const <SttSegment>[];
    throw StateError(
      'whisper_ggml returned text but no timestamped segments for '
      '"$audioPath" — segments unavailable; cannot align transcript',
    );
  }
  return segments
      .map((s) => SttSegment(from: s.fromTs, to: s.toTs, text: s.text))
      .toList(growable: false);
}
