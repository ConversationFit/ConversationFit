import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:conversationfit/detection_engine.dart';
import 'package:conversationfit/features/analysis/analysis_service.dart';
import 'package:conversationfit/features/audio_capture/audio_buffer.dart';
import 'package:conversationfit/features/audio_capture/capture_service.dart';
import 'package:conversationfit/features/audio_capture/mic_permission.dart';
import 'package:conversationfit/features/audio_capture/mic_recorder.dart';
import 'package:conversationfit/features/audio_capture/ring_buffer.dart';
import 'package:conversationfit/features/audio_capture/snippet_extractor.dart';
import 'package:conversationfit/features/comprehension/comprehension_classifier.dart';
import 'package:conversationfit/features/comprehension/comprehension_dispatcher.dart';
import 'package:conversationfit/features/comprehension/gemma_classifier.dart';
import 'package:conversationfit/features/comprehension/llm_model_config.dart';
import 'package:conversationfit/features/comprehension/llm_model_store.dart';
import 'package:conversationfit/features/nuis/nui_reader.dart';
import 'package:conversationfit/features/nuis/nui_writer.dart';
import 'package:conversationfit/features/learning/difficulty_model.dart';
import 'package:conversationfit/features/settings/app_settings.dart';
import 'package:conversationfit/features/storage/analysis_store.dart';
import 'package:conversationfit/features/stt/stt_config.dart';
import 'package:conversationfit/features/stt/stt_engine.dart';
import 'package:conversationfit/features/stt/stt_inbox.dart';
import 'package:conversationfit/features/stt/stt_model_store.dart';
import 'package:conversationfit/features/stt/stt_serial.dart';
import 'package:conversationfit/features/stt/whisper_stt_engine.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:whisper_ggml/whisper_ggml.dart';

// ---------------------------------------------------------------------------
// Shared synthetic building blocks — reused by BOTH the minimal STT-only
// [SyntheticPipeline] and the engine-driven [EngineDrivenPipeline]. Kept as
// top-level helpers so the two variants share the exact
// same STT/model-staging/dispatcher wiring instead of forking a divergent
// copy.
// ---------------------------------------------------------------------------

/// Pre-stages a fake "model" under `<tmpRoot>/models/`, already marked active
/// for the [SttQuantization.q5_1] spec, so [SttModelStore] short-circuits on
/// the variant-marker no-op path at warm-up — no network, no asset bundle,
/// and no disk write once the pipeline is running.
Future<SttModelStore> _stageFakeSttStore(Directory tmpRoot) async {
  final modelDir = Directory('${tmpRoot.path}/models');
  await modelDir.create();
  await File('${modelDir.path}/ggml-tiny.bin').writeAsBytes(const [0, 0, 0]);
  await File('${modelDir.path}/ggml-tiny.bin.variant')
      .writeAsString(SttQuantization.q5_1.fileSuffix);
  return SttModelStore(
    modelDirResolver: () async => modelDir.path,
    downloadBytes: (_) async => throw 'audit: no network allowed',
    loadAsset: (_) async => throw 'audit: no assets in synthetic build',
  );
}

/// Production STT engine wired to the [store]/[inbox] seams, with the real
/// whisper.cpp call replaced by a deterministic synthetic transcript the rule
/// classifier hits on — exercises the WAV writer + `stt_inbox/` handoff
/// end-to-end without device hardware or model files.
WhisperSttEngine _buildSyntheticStt({
  required SttModelStore store,
  required SttInbox inbox,
  required SttSerialChain chain,
}) =>
    WhisperSttEngine(
      spec: const SttModelSpec(
        model: WhisperModel.tiny,
        quantization: SttQuantization.q5_1,
      ),
      store: store,
      inbox: inbox,
      chain: chain,
      transcribe: ({
        required model,
        required audioPath,
        required language,
      }) async =>
          'Hä? Was hast du gesagt?',
    );

/// Dispatcher whose fake LLM always classifies `trouble: true` fast — so
/// every engine cycle auto-triggers an NUI when persistence is on.
ComprehensionDispatcher _buildTroubleDispatcher() => ComprehensionDispatcher(
      // Echo the transcript as evidence so this stays an always-trouble
      // fake under the evidence gate.
      llmClassify: (transcript) async =>
          (trouble: true, latencyMs: 5, evidence: transcript),
    );

/// A short synthetic PCM16 broadband-noise buffer, long enough for the analysis
/// analysis pass's 2048-sample deficit-SNR window to produce finite (non
/// `-inf`) per-band values — silence would yield `-inf` bands, which
/// `AnalysisEvent`'s constructor rejects. Mirrors detection_engine_test's
/// `_analysisReadySamples`.
List<int> _analysisReadyNoise({int count = 32000, int seed = 7}) {
  final rng = math.Random(seed);
  return List<int>.generate(
      count, (_) => ((rng.nextDouble() * 2 - 1) * 6000).round());
}

/// Composes the production STT + comprehension code paths against
/// synthetic in-RAM PCM data for the privacy audit tests. The real
/// Whisper / Gemma runtimes are not exercised (those need device
/// hardware + model files); the WAV writer, SttInbox, model-store
/// staging code path, and dispatcher are exercised end-to-end.
///
/// This is the minimal, engine-less variant used by the "capture-off /
/// no-persistence" no-disk and no-network assertions — it never touches the
/// NUI-bundle writer, so no audio/transcript ever reaches disk outside
/// the `stt_inbox/` allowlist. The engine-driven persistence matrix lives in
/// [EngineDrivenPipeline] below.
class SyntheticPipeline {
  final SttInbox sttInbox;
  final WhisperSttEngine stt;
  final ComprehensionDispatcher classifier;

  SyntheticPipeline._({
    required this.sttInbox,
    required this.stt,
    required this.classifier,
  });

  static Future<SyntheticPipeline> build({
    required Directory tmpRoot,
  }) async {
    final store = await _stageFakeSttStore(tmpRoot);
    final chain = SttSerialChain();
    final inbox = SttInbox(cacheDirResolver: () async => tmpRoot, chain: chain);
    final stt = _buildSyntheticStt(store: store, inbox: inbox, chain: chain);
    final dispatcher = _buildTroubleDispatcher();
    return SyntheticPipeline._(
      sttInbox: inbox,
      stt: stt,
      classifier: dispatcher,
    );
  }

  /// Runs the pipeline once with a synthetic snippet. Returns
  /// [PipelineRunOutcome] for the audit tests.
  Future<PipelineRunOutcome> runOnce() async {
    final buffer = RingBuffer(
      windowSize: const Duration(seconds: 60),
      sampleRateHz: 16000,
    );
    // Synthesise 10 s of silence — exercises the WAV writer's payload
    // path at the right size for the spec's 10 s snippet window.
    buffer.push(List<int>.filled(16000 * 10, 0));
    final snippet = extractSnippet(buffer);
    final transcript = await stt.transcribe(snippet);
    final classification = await classifier.classify(transcript);
    return PipelineRunOutcome(
      transcript: transcript,
      classification: classification,
    );
  }

  /// Repeated [runOnce] N times. Use N=6 to represent 60 s of audio
  /// coverage (six 10 s snippets) per the spec's "at least 60 seconds"
  /// wording — the wall-clock test stays fast because no real
  /// inference happens, but the full disk-touching code path is
  /// exercised six times.
  Future<List<PipelineRunOutcome>> runSequence({int n = 6}) async {
    final out = <PipelineRunOutcome>[];
    for (var i = 0; i < n; i++) {
      out.add(await runOnce());
    }
    return out;
  }
}

class PipelineRunOutcome {
  final SttResult transcript;
  final Classification classification;
  const PipelineRunOutcome({
    required this.transcript,
    required this.classification,
  });
}

// ---------------------------------------------------------------------------
// Engine-driven variant — the two-branch persistence matrix.
// ---------------------------------------------------------------------------

/// FFI [StoreBackend] for host-VM tests — plain sqlite3, no SQLCipher native
/// lib required (same pattern as detection_engine_test /
/// metadata_store_audit_test). The metadata store's own writes go through
/// this native path, not `dart:io`, so the disk-write audit never sees them —
/// which is correct: the encrypted metadata store is out of the audio-bearing
/// disk audit's scope by design.
class _FfiStoreBackend implements StoreBackend {
  @override
  Future<Database> open(
    String path, {
    required String password,
    required int version,
    required FutureOr<void> Function(Database, int) onCreate,
    required FutureOr<void> Function(Database, int, int) onUpgrade,
  }) {
    sqfliteFfiInit();
    return databaseFactoryFfi.openDatabase(
      path,
      options: OpenDatabaseOptions(
        version: version,
        onCreate: onCreate,
        onUpgrade: onUpgrade,
      ),
    );
  }
}

/// Inert foreground-task API — the engine's [CaptureService] lifecycle calls
/// go nowhere (no platform channel, no notification).
class _NoopForegroundTaskApi implements ForegroundTaskApi {
  bool _running = false;

  @override
  Future<void> init({
    required AndroidNotificationOptions androidNotificationOptions,
    required IOSNotificationOptions iosNotificationOptions,
    required ForegroundTaskOptions foregroundTaskOptions,
  }) async {}

  @override
  Future<ServiceRequestResult> startService({
    required int serviceId,
    required String notificationTitle,
    required String notificationText,
    required Function callback,
  }) async {
    _running = true;
    return ServiceRequestSuccess();
  }

  @override
  Future<ServiceRequestResult> stopService() async {
    _running = false;
    return ServiceRequestSuccess();
  }

  @override
  Future<bool> isRunningService() async => _running;
}

/// Recorder fake that implements [SpanReadableSource] over a REAL
/// [RingBuffer] holding synthetic PCM — the capability the engine's
/// auto-trigger / manual-flag paths require before they will write a bundle.
/// Reads flow through the production `RingBuffer.readSpan` and
/// `extractSnippet`, so the bundle audio is genuine buffer content, not a
/// canned [SpanRead].
class _RingBufferSpanRecorder implements RecordingSource, SpanReadableSource {
  final RingBuffer _buffer = RingBuffer(
    windowSize: const Duration(seconds: 60),
    sampleRateHz: micSampleRateHz,
  );
  bool _started = false;

  _RingBufferSpanRecorder() {
    // ~2 s of broadband noise — enough for a finite analysis pass and a
    // non-empty retrospect span; the ring buffer clamps a 60 s request down
    // to whatever it actually holds, exactly as a not-yet-full buffer does
    // on device.
    _buffer.push(_analysisReadyNoise());
  }

  @override
  bool get isRecording => _started;

  @override
  Future<void> start() async => _started = true;

  @override
  Future<void> stop() async => _started = false;

  @override
  Future<void> dispose() async {}

  @override
  Future<AudioSnippet> latestSnippet({Duration? length}) async =>
      extractSnippet(_buffer, length: defaultSnippetWindow);

  @override
  SpanRead readSpan({
    required Duration offsetFromNewest,
    required Duration length,
  }) =>
      _buffer.readSpan(offsetFromNewest: offsetFromNewest, length: length);
}

/// Drives the REAL [DetectionEngine] end-to-end against synthetic data, with
/// a [SpanReadableSource] recorder, a real analysis stage, and a real
/// [NuiWriter]/[NuiReader] rooted at the test temp dir. This is the
/// subject of the two-branch persistence matrix: the same wiring
/// runs with persistence OFF (no bundle writes) and ON
/// (auto/manual triggers write bundles confined to the `incidents/` tree).
///
/// The `NUIs` module deliberately reuses the STT/model-staging/dispatcher
/// builders above rather than forking them, so both variants exercise the
/// identical STT hot path.
class EngineDrivenPipeline {
  final DetectionEngine engine;
  final NuiWriter nuiWriter;
  final NuiReader nuiReader;
  final AnalysisStore store;
  final Directory tmpRoot;
  final AppSettings settings;

  EngineDrivenPipeline._({
    required this.engine,
    required this.nuiWriter,
    required this.nuiReader,
    required this.store,
    required this.tmpRoot,
    required this.settings,
  });

  /// Builds the pipeline (does NOT start the engine). Pre-staging the fake
  /// model and opening the store happen here, outside any audit zone, so the
  /// only disk activity a caller then observes inside `IOOverrides.runZoned`
  /// is the pipeline's own run.
  static Future<EngineDrivenPipeline> build({
    required Directory tmpRoot,
    required bool persistenceEnabled,
    int rollingWindowSeconds = 60,
    int retrospectWindowSeconds = 60,
  }) async {
    final settings = AppSettings(
      rollingWindowSeconds: rollingWindowSeconds,
      retrospectWindowSeconds: retrospectWindowSeconds,
      nuiPersistenceEnabled: persistenceEnabled,
    );

    final chain = SttSerialChain();
    final inbox = SttInbox(cacheDirResolver: () async => tmpRoot, chain: chain);
    final sttStore = await _stageFakeSttStore(tmpRoot);
    final stt =
        _buildSyntheticStt(store: sttStore, inbox: inbox, chain: chain);
    final dispatcher = _buildTroubleDispatcher();

    // The engine holds a GemmaClassifier only for its warm-up lifecycle; the
    // injected text call makes warmUp() short-circuit before the (inert)
    // model store is ever consulted, and the trouble classification itself
    // comes from `dispatcher` above.
    final gemma = GemmaClassifier(
      spec: defaultLlmModel,
      store: LlmModelStore(
        supportDirResolver: () async => tmpRoot,
        downloadBytes: (_) async => throw 'audit: no network allowed',
        loadAsset: (_) async => throw 'audit: no assets in synthetic build',
      ),
      llmTextCall: (_) async => 'TROUBLE',
    );

    final store = AnalysisStore(
      backend: _FfiStoreBackend(),
      keyProvider: () async => 'privacy-audit-key',
      path: '${tmpRoot.path}/analysis.db',
    );
    await store.open();
    final analysis =
        AnalysisService(store: store, model: DifficultyModel.seeded(7));

    // Real bundle writer/reader rooted at the temp dir. The writer's default
    // encoder is the production AAC MethodChannel encoder, which falls back
    // to WAV under `flutter test` (no platform codec registered) — the same
    // fallback path a device without the codec takes. The caller
    // registers a null-returning mock handler for the channel so the fallback
    // is deterministic.
    final nuiWriter =
        NuiWriter(supportDirResolver: () async => tmpRoot);
    final nuiReader =
        NuiReader(supportDirResolver: () async => tmpRoot);

    final engine = DetectionEngine(
      permission: MicPermission(
        checker: () async => PermissionStatus.granted,
        requester: () async => PermissionStatus.granted,
      ),
      capture: CaptureService(api: _NoopForegroundTaskApi()),
      sttInbox: inbox,
      recorder: _RingBufferSpanRecorder(),
      stt: stt,
      gemma: gemma,
      dispatcher: dispatcher,
      // One chain for the inbox, whisper AND the engine (see [DetectionEngine]).
      sttChain: chain,
      analysis: analysis,
      ownsAnalysis: false,
      settings: settings,
      nuiWriter: nuiWriter,
    );

    return EngineDrivenPipeline._(
      engine: engine,
      nuiWriter: nuiWriter,
      nuiReader: nuiReader,
      store: store,
      tmpRoot: tmpRoot,
      settings: settings,
    );
  }

  /// The `stt_inbox/` allowlist prefix — the only sanctioned audio-bearing
  /// disk location with persistence off.
  String get sttInboxPrefix => '${tmpRoot.path}/$sttInboxDirName/';

  /// The published NUI-bundle tree prefix.
  String get nuisPrefix =>
      '${tmpRoot.path}/${NuiWriter.nuisDirName}/';

  /// The transient staging prefix a bundle is assembled in before its atomic
  /// rename into [nuisPrefix]. Allowlisted because the temp-dir +
  /// rename pattern means every bundle write physically lands
  /// here first; it is empty again once each capture's rename completes.
  String get nuisTmpPrefix =>
      '${tmpRoot.path}/${NuiWriter.tmpDirName}/';

  Future<void> start() => engine.start();

  /// Runs [n] capture→STT→classify→(maybe)persist cycles.
  Future<void> runCycles(int n) async {
    for (var i = 0; i < n; i++) {
      await engine.runOnce();
    }
  }

  /// Files a manual NUI at [offset] ("how long ago did it happen?"),
  /// migrated to the replay-review session API
  /// (rework-manual-flag-replay-selection): opens a review over the frozen
  /// snapshot and confirms at `snapshotLength − offset` (clamped to the
  /// snapshot start) — offset zero (the only value any caller here passes)
  /// confirms at the snapshot end, exactly like the superseded
  /// `flagManualNui(offset: Duration.zero)` did. Returns null (no
  /// bundle) if the engine can't open a review right now, same as the old
  /// method's persistence-off/no-span branches.
  Future<String?> flag({Duration offset = Duration.zero}) async {
    final session = engine.beginFlagReview();
    if (session == null) return null;
    var position = session.snapshotLength - offset;
    if (position < Duration.zero) position = Duration.zero;
    if (position > session.snapshotLength) position = session.snapshotLength;
    return session.confirmAt(position);
  }

  Future<void> stop() => engine.stop();

  Future<void> dispose() async {
    await engine.dispose();
    await store.close();
  }
}
