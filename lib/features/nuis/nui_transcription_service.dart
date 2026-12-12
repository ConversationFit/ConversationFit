import 'dart:async';
import 'dart:developer' as developer;
import 'dart:io';

import 'package:path_provider/path_provider.dart';
import 'package:whisper_ggml/whisper_ggml.dart'
    show WhisperAudioConvert, WhisperModel;

import '../audio_capture/processing_keeper.dart';
import '../settings/app_settings.dart';
import '../settings/settings_service.dart';
import '../stt/speech_region_detector.dart';
import '../stt/stt_config.dart';
import '../stt/stt_engine.dart';
import '../stt/stt_inbox.dart';
import '../stt/stt_model_store.dart';
import '../stt/stt_serial.dart';
import '../stt/whisper_stt_engine.dart';
import 'nui_reader.dart';
import 'session_recorder.dart' show RecordedCycle;
import 'snippet_encoder.dart';
import 'transcript_format.dart';

/// Sentinel for [NuiTranscriptionService]'s `detector` argument. It lets
/// the constructor tell an *omitted* detector (→ build the production
/// [SileroSpeechRegionDetector]) apart from an explicit `null` (→ speech-region
/// gating disabled), a distinction a plain nullable default cannot express.
const Object _detectorUnset = _DetectorUnset();

class _DetectorUnset {
  const _DetectorUnset();
}

/// Thrown when review-time transcription of an NUI bundle fails at a
/// step the caller can retry — audio decode, model staging, or the STT run
/// itself. [reason] is a human-readable explanation the UI surfaces next to
/// the retry affordance (NUI-capture spec "A transcription failure …
/// SHALL … present a retry affordance").
///
/// The service guarantees the bundle's existing (provisional) `transcript.txt`
/// is left byte-for-byte untouched on every path that throws this — the
/// atomic replacement is only ever attempted after a successful STT run.
class NuiTranscriptionException implements Exception {
  final String reason;

  NuiTranscriptionException(this.reason);

  @override
  String toString() => 'NUITranscriptionException: $reason';
}

/// Low-level audio-decode seam. Decodes [input] to a 16 kHz mono
/// `pcm_s16le` WAV written at [output], returning whether the decode
/// succeeded (the output file exists and is usable). Production binds to
/// [WhisperAudioConvert] (ffmpeg_kit, bundled inside `whisper_ggml`); host
/// tests inject a fake that writes a canned WAV so the pipeline runs without
/// a native codec.
typedef NuiAudioDecodeCall = Future<bool> Function({
  required File input,
  required File output,
});

/// Orchestrates the review-time re-transcription path: given a
/// persisted NUI bundle, it transcribes the bundle's *own* audio and
/// atomically replaces that bundle's `transcript.txt` with the result — the
/// fix for the coverage bug where `transcript.txt` was a wall-clock slice of
/// the RAM per-cycle log rather than a transcription of the bundle audio.
///
/// The whole job — decode → STT → unlink — runs as one unit on the
/// process-wide [SttSerialChain], so it never overlaps a capture
/// cycle's snippet transcription and the inbox sweep can never unlink a WAV
/// this job just staged. The chain is *zone-reentrant*: the inner
/// [WhisperSttEngine.transcribeWavFile] call and the closing
/// [SttInbox.clearAll] both re-enter the same chain instance from inside the
/// job's own work item and therefore run inline rather than deadlocking on
/// the tail this job still holds (see [SttSerialChain] doc). For that to hold,
/// the engine, the inbox, and this service must share one chain instance — in
/// production all three default to [SttSerialChain.shared]; tests inject one
/// fresh chain into all of them.
///
/// ## Privacy posture
///
/// Review-time re-transcription is sanctioned regardless of the capture
/// switch, but stays inside the existing allowlists:
///
/// * It reads audio **only** from the target bundle (`<bundle>/audio.m4a` or
///   `<bundle>/audio.wav`), resolved through [NuiReader].
/// * A `.m4a` bundle is decoded into the STT `stt_inbox/` allowlist; the
///   decoded WAV — and any sibling ffmpeg output — is unlinked via
///   [SttInbox.clearAll] on **every** exit path (success, decode failure, STT
///   failure), leaving the inbox empty.
/// * A `.wav` bundle is already the snippet-encoder WAV fallback format
///   (`pcm16-wav`: 16 kHz **mono** signed-16-bit PCM — the mic runs at
///   [micSampleRateHz] and `buildPcm16WavBytes` writes mono, so it needs no
///   resample or re-mux). It is handed to STT **in place** — read directly
///   from inside the bundle, never copied out. This in-bundle read is the one
///   audio read outside `stt_inbox/` the privacy suite sanctions for this
///   path.
/// * The only write is an atomic replacement of the bundle's own
///   `transcript.txt` (same-directory `transcript.txt.tmp` + `rename`) — no
///   new disk location, no network.
/// * Speech-region gating hands the [SpeechRegionDetector] that
///   same already-decoded `wavPath` and nothing else; the Silero model is a
///   bundled asset (no network) and detection writes nothing. So the VAD step
///   adds no audio read beyond what STT already touched and no new write — the
///   NUI-bundle and no-network invariants are unchanged.
class NuiTranscriptionService {
  final Future<Directory> Function() _supportDirResolver;
  final Future<Directory> Function() _cacheDirResolver;
  final NuiReader _reader;
  final SttInbox _inbox;
  final NuiAudioDecodeCall _decode;

  /// Injected engine provider, or null to build the production default
  /// lazily ([_buildDefaultEngine]) — which needs `this` and so cannot be an
  /// initializer-list default.
  final Future<WhisperSttEngine> Function()? _injectedEngineProvider;
  final DateTime Function() _clock;
  final SttSerialChain _chain;

  /// Keeps the process in a foreground service while a transcription runs,
  /// so an on-demand run survives a screen-off on the big cores. Null: no
  /// service.
  final ProcessingKeeper? _keeper;

  /// Engine for the on-demand Turbo run, or null for the production default.
  final Future<WhisperSttEngine> Function()? _injectedTurboEngineProvider;

  /// Whether a spec's model file is on disk, or null for the store check.
  final Future<bool> Function(SttModelSpec spec)? _injectedModelStaged;

  /// Speech-region detector used to gate whisper segments, or
  /// `null` when gating is disabled. Defaults to the production
  /// [SileroSpeechRegionDetector]; tests inject a fake or `null`.
  final SpeechRegionDetector? _detector;

  /// In-flight de-duplication: while a bundle name is
  /// present here, [transcribeBundle] returns the same `Future` to any new
  /// caller instead of starting a second decode, so the NUI-detail screen's
  /// auto-run and a background pass over stored bundles can never transcribe
  /// one bundle twice at once. Entries are removed once their future settles
  /// (success or failure), so a later, non-overlapping call for the same
  /// name still starts a fresh run.
  final Map<String, Future<String>> _inFlight = {};

  /// All seams default to production wiring; tests inject fakes.
  ///
  /// * [supportDirResolver] — app-support root (default
  ///   [getApplicationSupportDirectory], same pattern as [NuiReader] /
  ///   `NuiWriter`); backs both the bundle reader and the settings load
  ///   the default engine uses.
  /// * [cacheDirResolver] — app-cache root (default
  ///   [getApplicationCacheDirectory], same pattern as [SttInbox]); locates
  ///   the `stt_inbox/` decode-scratch directory (both this service's decode
  ///   output and the [SttInbox] sweep resolve through it).
  /// * [engineProvider] — builds the [WhisperSttEngine] used for the run;
  ///   the default resolves the STT spec from settings via [reviewSttSpec] —
  ///   the REVIEW model (`settings.reviewSttModel`, default `small`) + the
  ///   `settings.sttVariant`, sharing this service's [SttInbox] and
  ///   [SttSerialChain] so reentrancy holds. Unlike `DetectionEngine` (live,
  ///   `settings.sttModel`), the review path takes the review model — the two
  ///   are split.
  /// * [decode] — the `.m4a` → WAV seam (default [WhisperAudioConvert]).
  /// * [clock] — stamps the full-transcript header (default
  ///   [DateTime.now]; the value is emitted as UTC ISO-8601).
  /// * [chain] — the process-wide STT serial chain (default
  ///   [SttSerialChain.shared]; tests inject a fresh instance shared with the
  ///   engine under test).
  /// * [detector] — the speech-region detector that gates whisper segments
  ///   Omitted ⇒ the production [SileroSpeechRegionDetector];
  ///   explicit `null` ⇒ gating disabled (segments pass through, degrading to
  ///   the language-auto + repetition-collapse behavior); tests inject a fake.
  ///   The distinction between "omitted" and "null" is carried by
  ///   [_detectorUnset].
  NuiTranscriptionService({
    Future<Directory> Function()? supportDirResolver,
    Future<Directory> Function()? cacheDirResolver,
    Future<WhisperSttEngine> Function()? engineProvider,
    NuiAudioDecodeCall? decode,
    DateTime Function()? clock,
    SttSerialChain? chain,
    Object? detector = _detectorUnset,
    Future<WhisperSttEngine> Function()? turboEngineProvider,
    Future<bool> Function(SttModelSpec spec)? modelStaged,
    ProcessingKeeper? keeper,
  })  : _keeper = keeper,
        _injectedTurboEngineProvider = turboEngineProvider,
        _injectedModelStaged = modelStaged,
         _supportDirResolver =
            supportDirResolver ?? getApplicationSupportDirectory,
        _cacheDirResolver =
            cacheDirResolver ?? getApplicationCacheDirectory,
        _reader = NuiReader(supportDirResolver: supportDirResolver),
        _inbox = SttInbox(
          cacheDirResolver: cacheDirResolver,
          chain: chain ?? SttSerialChain.shared,
        ),
        _decode = decode ?? _defaultDecode,
        _injectedEngineProvider = engineProvider,
        _clock = clock ?? DateTime.now,
        _chain = chain ?? SttSerialChain.shared,
        _detector = identical(detector, _detectorUnset)
            ? SileroSpeechRegionDetector()
            : detector as SpeechRegionDetector?;

  /// Transcribes the persisted audio of bundle [bundleName] and atomically
  /// replaces that bundle's `transcript.txt` with a full-audio transcript
  /// returning the new transcript **without** its header line
  /// — display-ready, matching [NuiDetail.transcriptText] semantics so
  /// the UI can render the return value directly.
  ///
  /// Retry semantics: this always re-transcribes, even for a bundle whose
  /// `transcript.txt` is already full — the UI gates *auto*-runs on the
  /// provisional flag, not this service, so an explicit retry or re-run
  /// simply overwrites the previous result.
  ///
  /// Throws [NuiTranscriptionException] on decode, model-staging, or STT
  /// failure, and when the run recognized no words while the existing
  /// transcript holds some; the bundle's existing `transcript.txt` is left
  /// untouched and the inbox is left empty in every failure path.
  ///
  /// A call for a [bundleName] already being transcribed returns
  /// the SAME future the earlier call returned, rather than starting a
  /// second decode of the same audio; both callers see one result. A call
  /// that arrives after the earlier one has already finished is not
  /// affected and runs its own fresh transcription.
  Future<String> transcribeBundle(String bundleName, {int? threads}) {
    final existing = _inFlight[bundleName];
    if (existing != null) return existing;
    final future = _leased(() => _transcribeBundleUncached(bundleName, threads: threads));
    _inFlight[bundleName] = future;
    // `.then(..., onError: ...)` rather than `.whenComplete`: whenComplete's
    // chained future re-throws the original error, and since this chained
    // future is otherwise unobserved, an errored transcription would report
    // as an extra unhandled exception on top of the one the caller of
    // [transcribeBundle] already sees via `future` itself. Providing
    // `onError` here absorbs it into this (discarded) cleanup future
    // instead. The callback bodies discard `_inFlight.remove`'s return value
    // (the block form, not `=>`) rather than returning it: that return value
    // IS `future` itself (the map stored `future` under this key), and
    // returning a future from a `then` callback makes `then` flatten
    // (re-await) it, re-throwing the very error this callback exists to
    // absorb.
    unawaited(future.then(
      (_) {
        _inFlight.remove(bundleName);
      },
      onError: (_) {
        _inFlight.remove(bundleName);
      },
    ));
    return future;
  }

  /// Runs [work] holding a foreground-service lease, if a keeper is wired.
  Future<T> _leased<T>(Future<T> Function() work) async {
    final keeper = _keeper;
    if (keeper == null) return work();
    await keeper.acquire('Transcribing the recording');
    try {
      return await work();
    } finally {
      await keeper.release();
    }
  }

  /// The Turbo spec of the on-demand run (q5_0 is the only quantization
  /// published for it, see [SttModelSpec.effectiveQuantization]).
  static const SttModelSpec turboSpec = SttModelSpec(
    model: WhisperModel.turbo,
    quantization: SttQuantization.q5_0,
    source: SttModelSource.publicDownload,
  );

  /// Header label of a Turbo transcript, `<model>-<quantization>`.
  static String get turboLabel =>
      '${turboSpec.model.modelName}-${turboSpec.effectiveQuantization.fileSuffix}';

  /// Whether the Turbo model file is already on this device, i.e. whether a
  /// Turbo run needs the download first.
  Future<bool> isTurboModelStaged() =>
      (_injectedModelStaged ?? (spec) => SttModelStore().isStaged(spec))(
          turboSpec);

  /// [transcribeBundle] with the Turbo model instead of the review setting's.
  /// Uses the same decode, gate, format and atomic replace; the header names
  /// the model.
  /// The model download, when needed, happens first and reports to
  /// [onDownload]; it runs outside the serial chain so live capture is not
  /// held up by it, while the transcription itself queues on the chain.
  Future<String> transcribeBundleWithTurbo(String bundleName,
      {void Function(int received, int? total)? onDownload}) {
    final key = 'turbo:$bundleName';
    final existing = _inFlight[key];
    if (existing != null) return existing;
    final future = _leased(() => _transcribeBundleUncached(bundleName,
        turbo: true, onDownload: onDownload));
    _inFlight[key] = future;
    unawaited(future.then(
      (_) {
        _inFlight.remove(key);
      },
      onError: (_) {
        _inFlight.remove(key);
      },
    ));
    return future;
  }

  /// [transcribeCycle] with the Turbo model; see [transcribeBundleWithTurbo].
  Future<String> transcribeCycleWithTurbo({
    required String cycleDirPath,
    required String audioPath,
    required String audioFormat,
    void Function(int received, int? total)? onDownload,
    int? threads,
  }) {
    final key = 'turbo-cycle:$cycleDirPath';
    final existing = _inFlight[key];
    if (existing != null) return existing;
    final future = _leased(() => _transcribeCycleUncached(
        cycleDirPath, audioPath, audioFormat,
        turbo: true, onDownload: onDownload, threads: threads));
    _inFlight[key] = future;
    unawaited(future.then(
      (_) {
        _inFlight.remove(key);
      },
      onError: (_) {
        _inFlight.remove(key);
      },
    ));
    return future;
  }

  /// The engine for a run. A Turbo run stages its model here, before the
  /// serial chain is taken, so a long download never blocks live capture.
  Future<WhisperSttEngine> _engineFor(
      bool turbo, void Function(int received, int? total)? onDownload) async {
    if (!turbo) return (_injectedEngineProvider ?? _buildDefaultEngine)();
    try {
      final engine = await (_injectedTurboEngineProvider ??
          _buildTurboEngine)();
      await engine.warmUp(onDownload: onDownload);
      return engine;
    } catch (e) {
      throw NuiTranscriptionException(
          'The Turbo model could not be prepared: $e');
    }
  }

  Future<WhisperSttEngine> _buildTurboEngine() async => WhisperSttEngine(
        spec: turboSpec,
        store: SttModelStore(),
        inbox: _inbox,
        chain: _chain,
      );

  /// Transcribes a recorded test-session cycle's saved audio with the review
  /// model: the same decode, speech-region gate,
  /// repeat collapse and format as [transcribeBundle], written atomically to
  /// `RecordedCycle.reviewTranscriptName` in [cycleDirPath]; the live transcript is
  /// never touched. Returns the body, which may be empty when no words were
  /// recognized. Throws [NuiTranscriptionException] on failure. A call for a
  /// cycle already running returns the same future.
  Future<String> transcribeCycle({
    required String cycleDirPath,
    required String audioPath,
    required String audioFormat,
    int? threads,
  }) {
    final key = 'cycle:$cycleDirPath';
    final existing = _inFlight[key];
    if (existing != null) return existing;
    final future = _leased(() =>
        _transcribeCycleUncached(cycleDirPath, audioPath, audioFormat,
            threads: threads));
    _inFlight[key] = future;
    unawaited(future.then(
      (_) {
        _inFlight.remove(key);
      },
      onError: (_) {
        _inFlight.remove(key);
      },
    ));
    return future;
  }

  Future<String> _transcribeCycleUncached(
      String cycleDirPath, String audioPath, String audioFormat,
      {bool turbo = false,
      void Function(int received, int? total)? onDownload,
      int? threads}) async {
    final engine = await _engineFor(turbo, onDownload);
    final targetPath = '$cycleDirPath/${turbo ? RecordedCycle.turboTranscriptName : RecordedCycle.reviewTranscriptName}';
    final tmpPath = '$targetPath.tmp';
    return _chain.run<String>(() async {
      try {
        final wavPath = await _prepareWavFor(audioPath, audioFormat);
        final watch = Stopwatch()..start();
        final segments = await engine.transcribeWavFile(wavPath, threads: threads);
        final decodeMs = watch.elapsedMilliseconds;
        final gated = await _gateBySpeechRegions(segments, wavPath);
        final merged = collapseRepeats(gated);
        final variant =
            '${engine.spec.model.modelName}-${engine.spec.quantization.fileSuffix}';
        final (content, body) = _formatTranscript(variant, merged, decodeMs);
        final tmp = File(tmpPath);
        await tmp.writeAsString(content, flush: true);
        await tmp.rename(targetPath);
        return body;
      } on NuiTranscriptionException {
        await _deleteQuietly(tmpPath);
        rethrow;
      } catch (e) {
        await _deleteQuietly(tmpPath);
        throw NuiTranscriptionException(
          'Transcription of cycle "$cycleDirPath" failed: $e',
        );
      } finally {
        await _inbox.clearAll();
      }
    });
  }

  /// The decode, STT, and atomic-replace work for one bundle. Split out of
  /// [transcribeBundle] only to make room for that method's in-flight
  /// de-duplication; the retry semantics documented on
  /// [transcribeBundle] are implemented here unchanged.
  Future<String> _transcribeBundleUncached(String bundleName,
      {bool turbo = false,
      void Function(int received, int? total)? onDownload,
      int? threads}) async {
    final engine = await _engineFor(turbo, onDownload);
    final detail = await _reader.readNui(bundleName);
    final bundleDirPath = File(detail.audioPath).parent.path;
    final transcriptPath =
        '$bundleDirPath/${turbo ? NuiReader.turboTranscriptName : 'transcript.txt'}';
    final tmpPath = '$transcriptPath.tmp';

    return _chain.run<String>(() async {
      try {
        final wavPath =
            await _prepareWavFor(detail.audioPath, detail.audioFormat);
        final watch = Stopwatch()..start();
        final segments = await engine.transcribeWavFile(wavPath, threads: threads);
        final decodeMs = watch.elapsedMilliseconds;

        // Speech-region gating: drop whisper segments that fall in
        // non-speech (noise / silence) regions so they contribute no
        // hallucinated text. A VAD failure must NEVER fail transcription — it
        // degrades to un-gated segments (still language-auto + collapsed).
        final gated = await _gateBySpeechRegions(segments, wavPath);

        // Collapse whisper's repetition-loop hallucination (the same phrase
        // emitted several times back-to-back) before formatting.
        final merged = collapseRepeats(gated);

        final variant =
            '${engine.spec.model.modelName}-${engine.spec.quantization.fileSuffix}';
        final (content, body) = _formatTranscript(variant, merged, decodeMs);

        // A run that recognized no words never replaces a quick transcript
        // that holds some: the file stays as
        // it is and the caller reports a failure.
        if (!turbo &&
            body.trim().isEmpty &&
            detail.transcriptText.trim().isNotEmpty) {
          throw NuiTranscriptionException(
            'No words recognized in NUI "$bundleName"; quick transcript kept',
          );
        }

        // Atomic replace: same-directory tmp + rename. The rename is the only
        // moment `transcript.txt` changes, so a failure before it leaves the
        // provisional file byte-identical.
        final tmp = File(tmpPath);
        await tmp.writeAsString(content, flush: true);
        await tmp.rename(transcriptPath);
        return body;
      } on NuiTranscriptionException {
        await _deleteQuietly(tmpPath);
        rethrow;
      } catch (e) {
        await _deleteQuietly(tmpPath);
        throw NuiTranscriptionException(
          'Transcription of NUI "$bundleName" failed: $e',
        );
      } finally {
        // Unlink the decoded WAV (and any ffmpeg sibling output) on every
        // path. Runs inline via chain reentrancy. A `.wav`-fallback run
        // staged nothing, so this is a harmless no-op there.
        await _inbox.clearAll();
      }
    });
  }

  /// Resolves the WAV path to hand to STT. A `pcm16-wav` bundle is already
  /// 16 kHz mono PCM and is read in place; an AAC (`.m4a`) bundle is decoded
  /// into the `stt_inbox/` allowlist first.
  Future<String> _prepareWavFor(String audioPath, String audioFormat) async {
    if (audioFormat == EncodeResult.formatWav) {
      return audioPath;
    }
    final inboxDir = await _inboxDir();
    if (!await inboxDir.exists()) {
      await inboxDir.create(recursive: true);
    }
    final output = File('${inboxDir.path}/incident_decode.wav');
    final ok = await _decode(
      input: File(audioPath),
      output: output,
    );
    if (!ok || !await output.exists()) {
      throw NuiTranscriptionException(
        'Could not decode "$audioPath" to 16 kHz WAV for '
        'transcription.',
      );
    }
    return output.path;
  }

  /// Fraction of a whisper segment's duration that, on its own, keeps the
  /// segment: a segment that is *mostly* speech is speech. Half is a
  /// deliberately forgiving bar. This is not the only way in - see
  /// [_minSpeechOverlap].
  static const double _minSpeechFraction = 0.5;

  /// Absolute amount of detected speech that keeps a segment regardless of
  /// what share of it that is.
  ///
  /// Majority alone was wrong, and wrong in a way that always struck the end of
  /// a recording: whisper closes a file with one segment running from the last
  /// utterance to end-of-audio, so that segment always mixes speech with
  /// trailing silence and the more silence there is the more certain the drop.
  /// The error costs are asymmetric and the gate is biased accordingly:
  /// keeping a noisy segment costs one junk line the operator reads past,
  /// dropping a speech-bearing one destroys the record of the NUI under
  /// review. 500 ms is ~2x Silero's own 250 ms minimum region, so a single
  /// blip cannot carry a segment, while a short trouble phrase ("Wie bitte?",
  /// ~0.7-0.9 s) still survives inside a long window.
  static const Duration _minSpeechOverlap = Duration(milliseconds: 500);

  /// Keeps only whisper [segments] that carry detected speech - a majority of
  /// their duration ([_minSpeechFraction]) or at least [_minSpeechOverlap] of
  /// it - per the detected regions for the WAV at [wavPath].
  ///
  /// The detector reads only the same already-sanctioned [wavPath] the STT step
  /// used and writes nothing. If gating
  /// is disabled (`_detector == null`) or detection throws, the segments pass
  /// through un-gated — speech-region detection never fails the transcription,
  /// it only ever removes non-speech lines.
  Future<List<SttSegment>> _gateBySpeechRegions(
    List<SttSegment> segments,
    String wavPath,
  ) async {
    final detector = _detector;
    if (detector == null || segments.isEmpty) return segments;
    try {
      final regions = await detector.detect(wavPath);
      // Region boundaries only (seconds) — no audio/transcript content — to
      // diagnose gating on device.
      developer.log(
        'speech regions: ${regions.length} '
        '${regions.map((r) => '${r.start.inMilliseconds}-${r.end.inMilliseconds}ms').join(',')}',
        name: 'vad',
      );
      return segments.where((s) => _carriesSpeech(s, regions)).toList();
    } catch (e, stack) {
      logSpeechRegionDetectionFailure(e, stack);
      return segments; // graceful degrade: transcribe without VAD gating
    }
  }

  /// Whether segment [s] carries detected speech: either at least
  /// [_minSpeechFraction] of its duration or at least [_minSpeechOverlap] in
  /// absolute terms overlaps the detected speech [regions] (regions are
  /// disjoint and sorted, so their overlaps with `s` simply sum).
  static bool _carriesSpeech(SttSegment s, List<SpeechRegion> regions) {
    final durationUs = (s.to - s.from).inMicroseconds;
    if (durationUs <= 0) return false;
    var overlapUs = 0;
    for (final r in regions) {
      final lo = s.from > r.start ? s.from : r.start;
      final hi = s.to < r.end ? s.to : r.end;
      if (hi > lo) overlapUs += (hi - lo).inMicroseconds;
    }
    return overlapUs >= _minSpeechOverlap.inMicroseconds ||
        overlapUs / durationUs >= _minSpeechFraction;
  }

  /// Builds the full-transcript file body. Returns a record of
  /// `(content, body)`: [content] is the whole file — the
  /// `# transcribed from audio: <variant> <UTC>` header followed by one
  /// `[m:ss–m:ss] text` line per non-empty segment — and `body` is [content]
  /// minus the header line (what [transcribeBundle] returns, matching the
  /// header-stripped [NuiDetail.transcriptText]).
  (String, String) _formatTranscript(
      String variant, List<SttSegment> segments, int decodeMs) {
    final header = '$fullTranscriptHeaderPrefix $variant '
        '${_clock().toUtc().toIso8601String()} $decodeMsKey=$decodeMs';
    final body = StringBuffer();
    for (final segment in segments) {
      final text = segment.text.trim();
      if (text.isEmpty) continue;
      body
        ..write('[${_fmtOffset(segment.from)}–${_fmtOffset(segment.to)}] ')
        ..write(text)
        ..write('\n');
    }
    final bodyString = body.toString();
    return ('$header\n$bodyString', bodyString);
  }

  /// Formats an audio-relative offset as `m:ss` — minutes unpadded, seconds
  /// zero-padded to two digits (e.g. `0:05`, `1:07`, `12:00`).
  static String _fmtOffset(Duration d) {
    final minutes = d.inMinutes;
    final seconds = (d.inSeconds % 60).toString().padLeft(2, '0');
    return '$minutes:$seconds';
  }

  /// The `stt_inbox/` allowlist directory — resolved the same way [SttInbox]
  /// does (`<cache>/[sttInboxDirName]`) so this service's decode output and
  /// the inbox sweep land in exactly the same place.
  Future<Directory> _inboxDir() async {
    final cache = await _cacheDirResolver();
    return Directory('${cache.path}/$sttInboxDirName');
  }

  Future<void> _deleteQuietly(String path) async {
    try {
      final file = File(path);
      if (await file.exists()) await file.delete();
    } catch (_) {
      // Best-effort — a lingering tmp is overwritten by the next run.
    }
  }

  /// Default production engine (the provider used when no `engineProvider` is
  /// injected): resolves the STT spec from persisted settings and shares this
  /// service's inbox + chain so [WhisperSttEngine.transcribeWavFile] re-enters
  /// the chain inline. The spec comes from [reviewSttSpec] — the REVIEW-path
  /// model, split from the live per-cycle `settings.sttModel`.
  Future<WhisperSttEngine> _buildDefaultEngine() async {
    final settings =
        await SettingsService(supportDirResolver: _supportDirResolver).load();
    return WhisperSttEngine(
      spec: reviewSttSpec(settings),
      store: SttModelStore(),
      inbox: _inbox,
      chain: _chain,
    );
  }

  /// The STT spec the review path transcribes with: the REVIEW model
  /// (`settings.reviewSttModel`, default `small`) + the shared quantization
  /// variant. Split from the live per-cycle `settings.sttModel` so the
  /// transcript the operator reads is not capped by the live latency budget.
  /// Static so this
  /// wiring can be pinned by a test without adding to the instance interface
  /// (the widget-test stub `implements` this class and must not have to fake
  /// the private engine-building plumbing).
  static SttModelSpec reviewSttSpec(AppSettings settings) => SttModelSpec(
        model: settings.reviewSttModel,
        quantization: settings.sttVariant,
        source: SttModelSource.publicDownload,
      );

  static Future<bool> _defaultDecode({
    required File input,
    required File output,
  }) async {
    final result = await WhisperAudioConvert(
      audioInput: input,
      audioOutput: output,
    ).convert();
    return result != null;
  }
}
