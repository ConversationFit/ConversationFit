import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:conversationfit/detection_engine.dart';
import 'package:conversationfit/features/analysis/analysis_service.dart';
import 'package:conversationfit/features/audio_capture/audio_buffer.dart';
import 'package:conversationfit/features/audio_capture/capture_service.dart';
import 'package:conversationfit/features/audio_capture/mic_permission.dart';
import 'package:conversationfit/features/audio_capture/mic_recorder.dart';
import 'package:conversationfit/features/audio_capture/processing_keeper.dart';
import 'package:conversationfit/features/audio_capture/ring_buffer.dart';
import 'package:conversationfit/features/battery/battery_reader.dart';
import 'package:conversationfit/features/comprehension/comprehension_classifier.dart';
import 'package:conversationfit/features/comprehension/comprehension_dispatcher.dart';
import 'package:conversationfit/features/comprehension/gemma_classifier.dart';
import 'package:conversationfit/features/comprehension/llm_model_config.dart';
import 'package:conversationfit/features/comprehension/llm_model_store.dart';
import 'package:conversationfit/features/nuis/nui_reader.dart';
import 'package:conversationfit/features/nuis/nui_severity.dart';
import 'package:conversationfit/features/nuis/nui_writer.dart';
import 'package:conversationfit/features/nuis/session_recorder.dart';
import 'package:conversationfit/features/nuis/snippet_encoder.dart';
import 'package:conversationfit/features/nuis/transcript_log.dart';
import 'package:conversationfit/features/learning/difficulty_model.dart';
import 'package:conversationfit/features/learning/difficulty_trainer.dart';
import 'package:conversationfit/features/learning/model_store.dart';
import 'package:conversationfit/features/settings/app_settings.dart';
import 'package:conversationfit/features/settings/settings_service.dart';
import 'package:conversationfit/features/storage/analysis_store.dart';
import 'package:conversationfit/features/stt/speech_region_detector.dart';
import 'package:conversationfit/features/stt/stt_config.dart';
import 'package:conversationfit/features/stt/stt_engine.dart';
import 'package:conversationfit/features/stt/stt_inbox.dart';
import 'package:conversationfit/features/stt/stt_model_store.dart';
import 'package:conversationfit/features/stt/stt_serial.dart';
import 'package:conversationfit/features/stt/wav_writer.dart';
import 'package:conversationfit/features/stt/whisper_stt_engine.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/services.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:whisper_ggml/whisper_ggml.dart';

class _FakeCaptureApi implements ForegroundTaskApi {
  int initCount = 0;
  int startCount = 0;
  int stopCount = 0;
  bool running = false;

  @override
  Future<void> init({
    required AndroidNotificationOptions androidNotificationOptions,
    required IOSNotificationOptions iosNotificationOptions,
    required ForegroundTaskOptions foregroundTaskOptions,
  }) async {
    initCount++;
  }

  @override
  Future<ServiceRequestResult> startService({
    required int serviceId,
    required String notificationTitle,
    required String notificationText,
    required Function callback,
  }) async {
    startCount++;
    running = true;
    return ServiceRequestSuccess();
  }

  @override
  Future<ServiceRequestResult> stopService() async {
    stopCount++;
    running = false;
    return ServiceRequestSuccess();
  }

  @override
  Future<bool> isRunningService() async => running;
}

/// A capture API whose [stopService] never returns, the wedged-plugin shape
/// the bounded-teardown tests exercise.
class _HangingStopCaptureApi extends _FakeCaptureApi {
  @override
  Future<ServiceRequestResult> stopService() => Completer<ServiceRequestResult>().future;
}

/// A short synthetic PCM16 broadband-noise snippet, long enough (4096
/// samples ≈ 256 ms) for the analysis pass's 2048-sample deficit-SNR
/// window to produce a finite (non `-inf`) per-band summary. Needed
/// wherever a test wires a real [AnalysisService] — `persistEvent` (via
/// `AnalysisEvent`'s constructor) rejects any non-finite band value, which
/// is exactly what an empty/silent snippet's spectrum would otherwise
/// yield.
List<int> _analysisReadySamples({int samples = 4096, int seed = 7}) {
  final rng = math.Random(seed);
  return List<int>.generate(
      samples, (_) => ((rng.nextDouble() * 2 - 1) * 6000).round());
}

/// FFI [StoreBackend] for host-VM tests — plain sqlite3, no SQLCipher
/// native lib required (same pattern as
/// test/features/analysis/analysis_service_test.dart).
class _FfiAnalysisBackend implements StoreBackend {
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

/// A real [AnalysisService] (FFI-backed store + a seeded difficulty model)
/// for engine tests that exercise the auto-trigger hook — the
/// hook needs a real `analyze`/`persistEvent` round trip, not a fake.
Future<AnalysisService> _buildAnalysisService(Directory tmpDir) async {
  final store = AnalysisStore(
    backend: _FfiAnalysisBackend(),
    keyProvider: () async => 'engine-test-key',
    path: '${tmpDir.path}/analysis.db',
  );
  await store.open();
  return AnalysisService(store: store, model: DifficultyModel.seeded(7));
}

/// Builds a [SpanRead] with sane defaults — mirrors
/// the NUI writer tests' local helper.
SpanRead _spanRead({
  Duration requestedOffset = Duration.zero,
  required Duration requestedLength,
  Duration coveredOffset = Duration.zero,
  required Duration coveredLength,
  bool clamped = false,
}) =>
    SpanRead(
      samples: List<int>.generate(10, (i) => i),
      sampleRateHz: micSampleRateHz,
      requestedOffset: requestedOffset,
      requestedLength: requestedLength,
      coveredOffset: coveredOffset,
      coveredLength: coveredLength,
      clamped: clamped,
    );

/// Recorder fake for the auto-trigger tests: implements
/// [SpanReadableSource] with a controllable canned [SpanRead] (or `null`,
/// simulating a recorder that can't produce one), and records what the
/// engine asked for.
class _FakeSpanRecorder implements RecordingSource, SpanReadableSource {
  bool _started = false;
  SpanRead? nextSpan;
  Duration? lastOffsetFromNewest;
  Duration? lastLength;
  int readSpanCalls = 0;

  /// Clock for the snippet's `capturedAt`, the audio-window end used to stamp
  /// transcript lines. Defaults to `DateTime.now`; the
  /// transcript-slicing tests wire the engine's fake clock in so the window
  /// stamps are deterministic instead of real wall-clock.
  DateTime Function()? capturedAtFn;

  /// Per-call snippet PCM, so two overlapping cycles can be told apart by the
  /// byte length of the WAV each stages. Defaults to the shared 4096-sample
  /// noise every other test here uses.
  List<int> Function()? samplesFn;

  @override
  bool get isRecording => _started;

  @override
  Future<void> start() async => _started = true;

  @override
  Future<void> stop() async => _started = false;

  @override
  Future<void> dispose() async {}

  @override
  Future<AudioSnippet> latestSnippet({Duration? length}) async => AudioSnippet(
        samples: samplesFn == null ? _analysisReadySamples() : samplesFn!(),
        sampleRateHz: micSampleRateHz,
        capturedAt: (capturedAtFn ?? DateTime.now)(),
      );

  @override
  SpanRead? readSpan({
    required Duration offsetFromNewest,
    required Duration length,
  }) {
    readSpanCalls++;
    lastOffsetFromNewest = offsetFromNewest;
    lastLength = length;
    return nextSpan;
  }
}

/// Spy [NuiWriter]: records every `capture()` call's
/// arguments instead of touching disk, and can be told to throw to
/// exercise "a capture failure must not break the pipeline cycle".
class _SpyNuiWriter extends NuiWriter {
  /// The decision record the engine handed the writer, so a test can assert
  /// that an auto-trigger carries its source/latency/evidence and a manual
  /// flag carries none.
  NuiDecision? lastDecision;

  /// Severity and level handed to the writer.
  NuiSeverity? lastSeverity;
  double? lastRmsDbfs;

  int captureCalls = 0;
  NuiTrigger? lastTrigger;
  SpanRead? lastSpan;
  DateTime? lastPointOfTime;
  List<TranscriptLine>? lastTranscriptLines;
  List<List<double>>? lastSnrSeries;
  bool shouldThrow = false;
  NuiBundleResult result = const NuiBundleResult(
    bundleName: '21000102T030000Z-autodetected',
    bundleDirPath: '/fake/incidents/21000102T030000Z-autodetected',
    audioFormat: EncodeResult.formatWav,
  );

  /// Canned return for [enforceRetention] —
  /// bundle names the engine should treat as pruned and null the matching
  /// store refs for.
  List<String> retentionPruned = const [];
  int enforceRetentionCalls = 0;
  int? lastRetentionCap;

  /// The bundle the engine told the retention pass to spare: the one the
  /// capture that triggered the pass had just written.
  String? lastRetentionKeep;

  DateTime? lastMarkedStart;
  DateTime? lastMarkedEnd;

  /// The wall-clock instant the span's REQUESTED end maps to: no longer the
  /// same as [lastPointOfTime] once an auto bundle carries post-trigger audio.
  /// Null when the caller left it to default to the point of time.
  DateTime? lastSpanEndAt;

  @override
  Future<NuiBundleResult> capture({
    required NuiTrigger trigger,
    required SpanRead span,
    required DateTime pointOfTime,
    required List<TranscriptLine> transcriptLines,
    double? rmsDbfs,
    required bool difficulty,
    required List<List<double>> snrSeries,
    DateTime? spanEndAt,
    DateTime? markedStart,
    DateTime? markedEnd,
    NuiDecision? decision,
    NuiSeverity? severity,
    String? mic,
  }) async {
    lastDecision = decision;
    lastSeverity = severity;
    lastRmsDbfs = rmsDbfs;
    captureCalls++;
    lastTrigger = trigger;
    lastSpan = span;
    lastPointOfTime = pointOfTime;
    lastSpanEndAt = spanEndAt;
    lastTranscriptLines = transcriptLines;
    lastSnrSeries = snrSeries;
    lastMarkedStart = markedStart;
    lastMarkedEnd = markedEnd;
    if (shouldThrow) throw Exception('writer boom');
    return result;
  }

  @override
  Future<List<String>> enforceRetention({
    int cap = 50,
    String? keepBundle,
  }) async {
    enforceRetentionCalls++;
    lastRetentionCap = cap;
    lastRetentionKeep = keepBundle;
    return retentionPruned;
  }
}

/// Stub [SnippetEncoder] for the tests that drive a REAL [NuiWriter]:
/// writes a marker file at the contract path instead of reaching for the
/// platform AAC codec (unavailable under `flutter test`). Mirrors
/// test/features/incidents/nui_writer_test.dart's own stub.
class _StubEncoder implements SnippetEncoder {
  @override
  Future<EncodeResult> encodeToFile({
    required List<int> samples,
    required int sampleRateHz,
    required String outPathWithoutExtension,
  }) async {
    final path = '$outPathWithoutExtension.wav';
    await File(path).writeAsString('marker');
    return EncodeResult(path: path, format: EncodeResult.formatWav);
  }
}

/// Speech detector whose per-`detect` region output is scripted, so a test can
/// gate one cycle (no speech) and pass the next (speech present) with a single
/// engine. Records every staged WAV path it was handed. The final scripted
/// entry repeats for any calls past the script's length.
class _ScriptedSpeechDetector implements SpeechRegionDetector {
  final List<List<SpeechRegion>> _script;
  final List<String> seenWavPaths = <String>[];
  int calls = 0;

  _ScriptedSpeechDetector(this._script);

  @override
  Future<List<SpeechRegion>> detect(String wavPath) async {
    seenWavPaths.add(wavPath);
    final i = calls < _script.length ? calls : _script.length - 1;
    calls++;
    return _script[i];
  }

  @override
  Future<void> dispose() async {}
}

/// A real [ComprehensionDispatcher] that additionally records the
/// `detectedSpeech` it was called with. Verifies the engine wires
/// its own speech-gate measurement through to the dispatcher, rather than
/// asserting on the classification the real dispatcher would produce anyway.
class _SpyDispatcher extends ComprehensionDispatcher {
  int classifyCalls = 0;
  Duration? lastDetectedSpeech;

  _SpyDispatcher({required super.llmClassify});

  @override
  Future<Classification> classify(
    SttResult stt, {
    Duration? detectedSpeech,
  }) {
    classifyCalls++;
    lastDetectedSpeech = detectedSpeech;
    return super.classify(stt, detectedSpeech: detectedSpeech);
  }
}

/// Speech detector for the STT-serialization tests: appends what it did to a
/// shared event log, reads the WAV it was handed so a test can prove WHICH
/// cycle's audio was on disk at that moment, and optionally parks the first
/// call until [park] completes, holding its chain item open while another
/// cycle tries to use the same single `stt_inbox/audio.wav` slot.
class _WavGateDetector implements SpeechRegionDetector {
  final List<String> events;
  final List<SpeechRegion> regions;
  final Completer<void>? park;
  int calls = 0;

  _WavGateDetector({required this.events, this.regions = const [], this.park});

  @override
  Future<List<SpeechRegion>> detect(String wavPath) async {
    final n = ++calls;
    events.add('detect$n:start');
    if (n == 1 && park != null) await park!.future;
    // Read AFTER the park: whatever a concurrent cycle staged in the meantime
    // is what this call would have handed the detector.
    events.add('detect$n:read(${await File(wavPath).length()})');
    events.add('detect$n:end');
    return regions;
  }

  @override
  Future<void> dispose() async {}
}

/// An `LlmClassifyCall` that never answers on its own and counts every call:
/// a device inference still running when the next cycle arrives, which is the
/// state `ComprehensionDispatcher`'s single-flight slot exists for. The call
/// COUNT is what the slot tests assert.
class _ParkedLlm {
  final _pending =
      <Completer<({bool trouble, int latencyMs, String? evidence})>>[];

  int get calls => _pending.length;

  Future<({bool trouble, int latencyMs, String? evidence})> call(
      String transcript) {
    final completer =
        Completer<({bool trouble, int latencyMs, String? evidence})>();
    _pending.add(completer);
    return completer.future;
  }

  /// Answer everything still parked, so no `Future.timeout` timer outlives
  /// the test. The results go nowhere: their cycles were reported long ago.
  void answerAll() {
    for (final completer in _pending) {
      if (!completer.isCompleted) {
        completer.complete((trouble: false, latencyMs: 1, evidence: null));
      }
    }
  }
}

/// Polls until [done] holds (or [timeout] elapses): for waiting on a
/// concurrent cycle to reach a known point without a blind sleep.
Future<void> _waitUntil(
  bool Function() done, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!done() && DateTime.now().isBefore(deadline)) {
    await Future.delayed(const Duration(milliseconds: 5));
  }
}

DetectionEngine _buildEngine({
  required Directory tmpDir,
  MicPermissionStatus permResult = MicPermissionStatus.granted,
  _FakeCaptureApi? captureApi,
  AppSettings settings = const AppSettings(nuiPersistenceEnabled: true),
  AnalysisService? analysis,
  RecordingSource? recorder,
  NuiWriter? nuiWriter,
  DifficultyTrainerHook? trainDifficulty,
  DateTime Function()? now,
  // A trouble verdict must quote a phrase present in the transcript;
  // the harness's default transcript is 'Hä? Was?', so this is a SUPPORTED
  // trouble verdict.
  String llmReply = 'TROUBLE: "Hä?"',
  WhisperTranscribeCall? transcribe,
  Duration? cycleInterval,
  SpeechRegionDetector? speechDetector,
  // Bounded-teardown seams: a test that wants to
  // jam the chain passes its own; a test that exercises the teardown wait
  // ceiling passes a short one.
  SttSerialChain? sttChain,
  Duration? teardownStepTimeout,
  // Final-phase ceiling. Short by
  // default here, 2 s rather than the production 180 s, so a test that
  // stops with a cycle it never lets finish costs seconds, not minutes. A
  // test about the phase itself passes its own.
  Duration? finalPhaseTimeout,
  // Teardown order log: when given, the
  // classifier logs 'classifier release' and the inbox logs 'inbox sweep' on
  // every sweep, so a test can read the order stop() released things in.
  List<String>? eventLog,
  // Test-only seam for the single-flight slot tests: a dispatcher the test
  // built itself, so it can park an inference and watch the slot. Defaults to
  // the same real dispatcher over the fake Gemma every other test gets.
  ComprehensionDispatcher? dispatcher,
  // For tests that start the engine MORE THAN ONCE. `MicPermission.request()`
  // prompts at most once per app session (audio-capture spec, deny scenario),
  // so on the default wiring (checker denied, requester granted) a second
  // `start()` returns denied without prompting. Reporting the permission as
  // already granted models the ordinary device state (the user granted it in
  // an earlier session) and takes the check's short-circuit instead.
  bool micAlreadyGranted = false,
  // Battery reader seam.
  // Omitted means no reader, so no cycle takes a reading and the status
  // carries no level, which is what every test that predates it gets.
  BatteryReader? battery,
  // Test-session recording seams.
  SessionRecorder? sessionRecorder,
  bool testSessionRecordingEnabled = false,
  ProcessingKeeper? keeper,
  // Text model seam: builds the
  // classifier, so a test can hold or fail its warmUp.
  GemmaClassifier Function(LlmModelStore store)? gemmaBuilder,
}) {
  final permission = MicPermission(
    checker: () async => micAlreadyGranted
        ? PermissionStatus.granted
        : PermissionStatus.denied,
    requester: () async => permResult == MicPermissionStatus.granted
        ? PermissionStatus.granted
        : PermissionStatus.denied,
  );
  final capture = CaptureService(api: captureApi ?? _FakeCaptureApi());

  // Pre-stage a fake STT model file, already marked active for the
  // q5_1 spec built below, so warmUp short-circuits (see
  // stt_model_store's variant-marker no-op path).
  final modelDir = Directory('${tmpDir.path}/models')..createSync();
  File('${modelDir.path}/ggml-tiny.bin').writeAsBytesSync(const [0]);
  File('${modelDir.path}/ggml-tiny.bin.variant')
      .writeAsStringSync(SttQuantization.q5_1.fileSuffix);

  // One chain for the inbox, the whisper engine AND the engine's speech gate
  // rather than `SttSerialChain.shared`; see its doc's FakeAsync
  // hazard. A test that wants to observe the chain passes its own.
  final chain = sttChain ?? SttSerialChain();
  final inbox = eventLog == null
      ? SttInbox(cacheDirResolver: () async => tmpDir, chain: chain)
      : _LoggingInbox(eventLog,
          cacheDirResolver: () async => tmpDir, chain: chain);
  final sttStore = SttModelStore(
    modelDirResolver: () async => modelDir.path,
    downloadBytes: (_) async => throw 'no network in test',
    loadAsset: (_) async => throw 'no assets in test',
  );
  final stt = WhisperSttEngine(
    spec: const SttModelSpec(
      model: WhisperModel.tiny,
      quantization: SttQuantization.q5_1,
    ),
    store: sttStore,
    inbox: inbox,
    chain: chain,
    transcribe: transcribe ??
        ({required model, required audioPath, required language}) async =>
            'Hä? Was?',
  );
  // Pre-stage a fake LLM model.
  File('${modelDir.path}/${defaultLlmModel.fileName}')
      .writeAsBytesSync(const [0]);
  final llmStore = LlmModelStore(
    supportDirResolver: () async => modelDir,
    downloadBytes: (_) async => throw 'no network in test',
    loadAsset: (_) async => throw 'no assets in test',
  );
  final gemma = gemmaBuilder != null
      ? gemmaBuilder(llmStore)
      : eventLog == null
      ? GemmaClassifier(
          spec: defaultLlmModel,
          store: llmStore,
          llmTextCall: (prompt) async => llmReply,
        )
      : _LoggingGemma(
          eventLog,
          spec: defaultLlmModel,
          store: llmStore,
          llmTextCall: (prompt) async => llmReply,
        );
  final builtDispatcher = dispatcher ??
      ComprehensionDispatcher(
        llmClassify: buildLlmClassifyCall(gemma.classifyRaw),
      );
  // The MicRecorder constructor takes an AudioRecorder; we override
  // start/stop behaviour by passing a recorder we never actually use
  // (the engine in this test exercises start() then stop() but the
  // permission-denied path returns before recorder.start() is called).
  // Auto-trigger tests override this with a `_FakeSpanRecorder` to exercise
  // the auto-trigger hook's span-read capability check.
  return DetectionEngine(
    permission: permission,
    capture: capture,
    keeper: keeper,
    sttInbox: inbox,
    recorder: recorder ?? _NoopRecorder(),
    stt: stt,
    gemma: gemma,
    dispatcher: builtDispatcher,
    speechDetector: speechDetector,
    sttChain: chain,
    analysis: analysis,
    settings: settings,
    nuiWriter: nuiWriter,
    trainDifficulty: trainDifficulty,
    now: now,
    cycleInterval: cycleInterval,
    teardownStepTimeout:
        teardownStepTimeout ?? DetectionEngine.defaultTeardownStepTimeout,
    finalPhaseTimeout: finalPhaseTimeout ?? const Duration(seconds: 2),
    battery: battery,
    sessionRecorder: sessionRecorder,
    testSessionRecordingEnabled: testSessionRecordingEnabled,
  );
}

/// A [GemmaClassifier] whose warmUp waits on [gate] and fails with its
/// error, counting warmUps and releases.
class _GatedGemma extends GemmaClassifier {
  final Completer<void> gate = Completer<void>();
  int warmUps = 0;
  int releases = 0;

  _GatedGemma({required super.spec, required super.store})
      : super(llmTextCall: (prompt) async => 'TROUBLE: "Hä?"');

  @override
  Future<void> warmUp(
      {void Function(int received, int? total)? onDownload}) async {
    warmUps++;
    onDownload?.call(1024 * 1024, 4 * 1024 * 1024);
    await gate.future;
  }

  @override
  Future<void> release() async {
    releases++;
    await super.release();
  }
}

/// A [GemmaClassifier] that logs its release,
/// the one teardown step a test cannot otherwise observe: with an injected
/// text call, `classifyRaw` never consults the released model handle.
class _LoggingGemma extends GemmaClassifier {
  final List<String> events;

  _LoggingGemma(
    this.events, {
    required super.spec,
    required super.store,
    super.llmTextCall,
  });

  @override
  Future<void> release() async {
    events.add('classifier release');
    await super.release();
  }
}

/// An [SttInbox] that logs every sweep, the per-transcription cleanups
/// included, so the LAST 'inbox sweep' in the log is stop()'s own.
class _LoggingInbox extends SttInbox {
  final List<String> events;

  _LoggingInbox(this.events, {super.cacheDirResolver, super.chain});

  @override
  Future<void> clearAll() {
    events.add('inbox sweep');
    return super.clearAll();
  }
}

/// A capture API that logs its stop into a shared order log.
class _LoggingCaptureApi extends _FakeCaptureApi {
  final List<String> events;

  _LoggingCaptureApi(this.events);

  @override
  Future<ServiceRequestResult> stopService() {
    events.add('service stop');
    return super.stopService();
  }
}

/// A keeper that records, when it takes a lease, whether capture's service is
/// still running.
class _LoggingKeeper extends ProcessingKeeper {
  final List<String> events;
  final _FakeCaptureApi api;

  _LoggingKeeper(CaptureService service, this.events, this.api)
      : super(service: service);

  @override
  Future<void> acquire(String text, {bool adoptRunning = false}) {
    events.add('lease acquire (service running=${api.running})');
    return super.acquire(text, adoptRunning: adoptRunning);
  }
}

class _NoopRecorder implements RecordingSource {
  bool _started = false;

  @override
  bool get isRecording => _started;

  @override
  Future<void> start() async {
    _started = true;
  }

  @override
  Future<void> stop() async {
    _started = false;
  }

  @override
  Future<void> dispose() async {}

  @override
  Future<AudioSnippet> latestSnippet({Duration? length}) async {
    // Non-empty: tests wiring a real AnalysisService need a
    // finite per-band SNR summary out of `analyze()` — an empty/silent
    // snippet's spectrum yields `-inf` bands, which `AnalysisEvent`
    // rejects. Deliberately does NOT implement `SpanReadableSource` — this
    // fake exercises the auto-trigger hook's "recorder can't produce a
    // span" branch.
    return AudioSnippet(
      samples: _analysisReadySamples(),
      sampleRateHz: micSampleRateHz,
      capturedAt: DateTime.now(),
    );
  }
}

/// A [RecordingSource] whose stream can die mid-session in two modes. Both
/// leave the engine believing capture is running and `latestSnippet()`
/// returning data from a frozen ring buffer.
class _KillableRecorder implements RecordingSource, FreshnessReportingSource {
  bool _started = false;
  bool _dataStale = false;
  DateTime? _lastBytesAt;
  int startCount = 0;
  int stopCount = 0;

  /// What the engine's one restart attempt does. Throwing models a platform
  /// that refuses outright; [restartRecovers] false models the quieter
  /// failure, a plugin that reports success while the mic another app holds
  /// stays dead.
  bool restartThrows = false;
  bool restartRecovers = true;

  /// Mode one: the stream reports its own death, so recording
  /// stops and nothing else changes.
  void killStream() => _started = false;

  /// Mode two: the stream stays open, `isRecording` stays TRUE
  /// and no stream event ever fires, but bytes stop arriving. Invisible to
  /// anything that only reads stream state.
  void freezeData() => _dataStale = true;

  @override
  bool get isRecording => _started;

  @override
  DateTime? get lastBytesAt => _lastBytesAt;

  @override
  bool isStale({required Duration threshold}) => _dataStale;

  @override
  Future<void> start() async {
    // Mirrors `MicRecorder`'s own "already started" short-circuit, and it is
    // load-bearing for these tests: in the data-stale mode `_started` is
    // still true, so an engine that restarted with a bare `start()` would
    // silently do nothing here and `startCount` would never reach 2.
    if (_started) return;
    startCount++;
    if (startCount == 1) {
      _started = true;
      _dataStale = false;
      _lastBytesAt = DateTime.now();
      return;
    }
    if (restartThrows) throw StateError('mic unavailable, held elsewhere');
    _started = restartRecovers;
    if (restartRecovers) {
      // A live stream is delivering again, in both modes.
      _dataStale = false;
      _lastBytesAt = DateTime.now();
    }
  }

  @override
  Future<void> stop() async {
    stopCount++;
    _started = false;
  }

  @override
  Future<void> dispose() async {}

  @override
  Future<AudioSnippet> latestSnippet({Duration? length}) async => AudioSnippet(
        samples: _analysisReadySamples(),
        sampleRateHz: micSampleRateHz,
        capturedAt: DateTime.now(),
      );
}

/// A [RecordingSource] + [SpanReadableSource] backed by a real [RingBuffer],
/// for the flag-review session tests. Unlike `_FakeSpanRecorder`'s canned
/// [SpanRead], its `readSpan` returns a span whose sample count and covered
/// duration stay consistent — the session's `previewAt` math needs that —
/// and a test can push more PCM into [buffer] after a snapshot is frozen to
/// prove the frozen copy is immutable to the live buffer rolling on. Uses a
/// low, test-chosen sample rate so second-granularity spans stay light
/// (the engine never asserts a particular rate here; only the production
/// `MicRecorder` is pinned to `micSampleRateHz`).
class _BufferBackedRecorder implements RecordingSource, SpanReadableSource {
  final RingBuffer buffer;
  bool _started = false;

  /// Clock for the snippet's `capturedAt` audio-window END — see
  /// [_FakeSpanRecorder.capturedAtFn]. Lets a test pin a cycle's snippet to an
  /// instant in the past relative to the post-STT clock, modelling recognition
  /// landing well after the audio it covers.
  DateTime Function()? capturedAtFn;

  /// Per-call snippet PCM, so a test can give a cycle a judged window of a
  /// chosen LENGTH (the engine derives it from the sample count).
  /// Defaults to the shared 4096-sample noise.
  List<int> Function()? samplesFn;

  _BufferBackedRecorder(this.buffer);

  @override
  bool get isRecording => _started;

  @override
  Future<void> start() async => _started = true;

  @override
  Future<void> stop() async => _started = false;

  @override
  Future<void> dispose() async {}

  @override
  Future<AudioSnippet> latestSnippet({Duration? length}) async => AudioSnippet(
        samples: samplesFn == null ? _analysisReadySamples() : samplesFn!(),
        sampleRateHz: micSampleRateHz,
        capturedAt: (capturedAtFn ?? DateTime.now)(),
      );

  @override
  SpanRead readSpan({
    required Duration offsetFromNewest,
    required Duration length,
  }) =>
      buffer.readSpan(offsetFromNewest: offsetFromNewest, length: length);
}

/// Builds a [_BufferBackedRecorder] with [fillSeconds] of ramp PCM already
/// pushed at [sampleRateHz] into a [windowSeconds]-wide buffer — so a frozen
/// snapshot's covered length is exactly [fillSeconds].
///
/// [judgedSeconds], when given, makes every cycle's snippet that many seconds
/// of 16 kHz PCM, so the judged window the engine marks has a realistic
/// LENGTH instead of the 256 ms analysis snippet.
_BufferBackedRecorder _bufferRecorder({
  int sampleRateHz = 1000,
  int windowSeconds = 60,
  int fillSeconds = 40,
  int? judgedSeconds,
}) {
  final buffer =
      RingBuffer(windowSize: Duration(seconds: windowSeconds), sampleRateHz: sampleRateHz);
  if (fillSeconds > 0) {
    buffer.push(List<int>.generate(sampleRateHz * fillSeconds, (i) => 1 + (i % 100)));
  }
  final recorder = _BufferBackedRecorder(buffer);
  if (judgedSeconds != null) {
    final samples = _analysisReadySamples(samples: micSampleRateHz * judgedSeconds);
    recorder.samplesFn = () => samples;
  }
  return recorder;
}

/// Redirects `debugPrint` into a list for the duration of one test, so the
/// mic-watchdog tests can assert WHICH freeze mode the engine reported. The
/// two modes have different triggers, and the log is the only place an
/// operator can tell them apart after the fact.
List<String> _captureDebugPrint() {
  final lines = <String>[];
  final original = debugPrint;
  debugPrint = (String? message, {int? wrapWidth}) => lines.add(message ?? '');
  addTearDown(() => debugPrint = original);
  return lines;
}

/// Polls [getCount] until it reports the same value across two
/// consecutive [pollInterval] windows (bounded by [timeout]).
///
/// Both `DetectionEngine.stop()` and `beginFlagReview()` gate off future
/// periodic cycles synchronously (cancelling the timer / setting
/// `_cyclesSuspended`) but — by design — do not await a cycle already in
/// flight (`_cycleInFlight` true) at that instant; that legitimate
/// in-flight cycle keeps running and can grow a spy call count shortly
/// after the gate is set. Tests that need to snapshot "the count once
/// cycles have stopped" must quiesce past that completion first, rather
/// than snapshotting immediately and racing it.
Future<int> _quiesceCount(
  int Function() getCount, {
  Duration pollInterval = const Duration(milliseconds: 50),
  Duration timeout = const Duration(seconds: 1),
}) async {
  final deadline = DateTime.now().add(timeout);
  var last = getCount();
  while (DateTime.now().isBefore(deadline)) {
    await Future.delayed(pollInterval);
    final current = getCount();
    if (current == last) return current;
    last = current;
  }
  return last;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // DetectionEngine.production() settings-wiring tests below construct a
  // real `record`-package AudioRecorder (never `.start()` it). Its
  // constructor fires an unawaited platform-channel "create" call, so it
  // needs a mock handler under `flutter test` — same technique as
  // test/features/incidents/snippet_encoder_test.dart for its own
  // platform channel.
  const recordChannel = MethodChannel('com.llfbandit.record/messages');
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(recordChannel, (call) async => null);

  late Directory tmpDir;

  setUp(() async {
    tmpDir = await Directory.systemTemp.createTemp('detection_engine_test_');
  });

  tearDown(() async {
    if (await tmpDir.exists()) {
      await tmpDir.delete(recursive: true);
    }
  });

  test('start grants permission → succeeds → isRunning true', () async {
    final engine = _buildEngine(tmpDir: tmpDir);
    final outcome = await engine.start();
    expect(outcome, isA<StartedOk>());
    expect(engine.isRunning, true);
    await engine.stop();
    expect(engine.isRunning, false);
  });

  test('start with permission denied returns StartedPermissionDenied',
      () async {
    final engine = _buildEngine(
      tmpDir: tmpDir,
      permResult: MicPermissionStatus.denied,
    );
    final outcome = await engine.start();
    expect(outcome, isA<StartedPermissionDenied>());
    expect(engine.isRunning, false);
  });

  test('start triggers capture service start; stop triggers service stop',
      () async {
    final api = _FakeCaptureApi();
    final engine = _buildEngine(tmpDir: tmpDir, captureApi: api);
    await engine.start();
    expect(api.startCount, 1);
    await engine.stop();
    expect(api.stopCount, 1);
  });

  group('processing lease across stop', () {
    tearDown(() => CaptureService.processingActive = false);

    test('the lease is taken before any service stop and the service never '
        'goes down between capture and the pass', () async {
      final events = <String>[];
      final api = _LoggingCaptureApi(events);
      final keeper = _LoggingKeeper(CaptureService(api: api), events, api);
      final engine =
          _buildEngine(tmpDir: tmpDir, captureApi: api, keeper: keeper);
      await engine.start();
      expect(api.running, true);
      await engine.stop(keepProcessing: true);
      // Held: the capture service was adopted, not stopped.
      expect(api.stopCount, 0);
      expect(api.running, true);
      expect(keeper.leases, 1);
      expect(events.first, 'lease acquire (service running=true)');
      expect(events, isNot(contains('service stop')));
      await engine.releaseProcessingLease();
      expect(keeper.leases, 0);
      expect(api.stopCount, 1);
      expect(api.running, false);
      // Idempotent.
      await engine.releaseProcessingLease();
      expect(api.stopCount, 1);
    });

    test('a plain stop releases the lease before it returns', () async {
      final events = <String>[];
      final api = _LoggingCaptureApi(events);
      final keeper = _LoggingKeeper(CaptureService(api: api), events, api);
      final engine =
          _buildEngine(tmpDir: tmpDir, captureApi: api, keeper: keeper);
      await engine.start();
      await engine.stop();
      expect(keeper.leases, 0);
      expect(api.stopCount, 1);
      expect(events.indexOf('lease acquire (service running=true)'),
          lessThan(events.indexOf('service stop')));
    });
  });

  test('start writes nothing to the inbox; stop leaves it empty', () async {
    final engine = _buildEngine(tmpDir: tmpDir);
    // Fresh per-test chain, not SttSerialChain.shared (isolation invariant,
    // see SttSerialChain's doc); this inbox only inspects the tree.
    final inbox =
        SttInbox(cacheDirResolver: () async => tmpDir, chain: SttSerialChain());
    expect(await inbox.isEmpty(), true);
    await engine.start();
    expect(await inbox.isEmpty(), true);
    await engine.stop();
    expect(await inbox.isEmpty(), true);
  });

  test('runOnce throws if engine is not running', () async {
    final engine = _buildEngine(tmpDir: tmpDir);
    expect(() => engine.runOnce(), throwsA(isA<StateError>()));
  });

  test('runOnce produces a PipelineResult through the real dispatcher',
      () async {
    final engine = _buildEngine(tmpDir: tmpDir);
    await engine.start();
    final result = await engine.runOnce();
    expect(result.transcript.transcript, isNotEmpty);
    expect(result.classification.source,
        anyOf(sourceLlm, sourceRuleFallback));
    await engine.stop();
  });

  // A dead mic stream can leave stale data in the ring buffer while the
  // engine still reports recording. Each cycle checks the recorder first.
  group('a mic stream that died under a running engine', () {
    test('a healthy cycle never restarts the recorder', () async {
      final recorder = _KillableRecorder();
      final engine = _buildEngine(tmpDir: tmpDir, recorder: recorder);
      await engine.start();

      await engine.runOnce();

      expect(recorder.startCount, 1);
      await engine.stop();
    });

    test('a dead recorder is restarted once and the cycle completes', () async {
      final recorder = _KillableRecorder();
      final engine = _buildEngine(tmpDir: tmpDir, recorder: recorder);
      await engine.start();
      recorder.killStream();

      final result = await engine.runOnce();

      expect(recorder.startCount, 2);
      expect(recorder.isRecording, isTrue);
      expect(engine.isRunning, isTrue);
      // The cycle runs to completion on the refilling buffer rather than
      // being abandoned: capture recovering is not an error.
      expect(result.transcript.transcript, isNotEmpty);
      await engine.stop();
    });

    test('a restart that throws ends capture, visibly and once', () async {
      final recorder = _KillableRecorder()..restartThrows = true;
      final engine = _buildEngine(tmpDir: tmpDir, recorder: recorder);
      await engine.start();
      recorder.killStream();

      await expectLater(
        engine.runOnce(),
        throwsA(isA<StateError>().having((e) => e.message, 'message',
            contains('could not be restarted'))),
      );

      // `isRunning` false is what flips the Production master switch back
      // off: it renders the engine's own state, not a local bool.
      expect(engine.isRunning, isFalse);
      // One attempt, not a retry loop inside the cycle.
      expect(recorder.startCount, 2);
      // Twice: the restart tears the source down before bringing it up, and
      // the engine's own teardown stops it again on the way out.
      expect(recorder.stopCount, 2);
    });

    test('a restart that reports success on a still-dead mic ends capture too',
        () async {
      final recorder = _KillableRecorder()..restartRecovers = false;
      final engine = _buildEngine(tmpDir: tmpDir, recorder: recorder);
      await engine.start();
      recorder.killStream();

      await expectLater(engine.runOnce(), throwsA(isA<StateError>()));

      expect(engine.isRunning, isFalse);
      expect(recorder.startCount, 2);
    });

    // Bytes can stop arriving while the stream remains open and reports
    // recording. Checking stream state alone cannot detect this freeze.
    test('a frozen stream that still reports recording is caught by the '
        'byte-freshness watchdog', () async {
      final recorder = _KillableRecorder();
      final engine = _buildEngine(tmpDir: tmpDir, recorder: recorder);
      await engine.start();
      recorder.freezeData();
      // The distinguishing feature of this mode: nothing about the stream's
      // own state says anything is wrong.
      expect(recorder.isRecording, isTrue);

      final result = await engine.runOnce();

      expect(recorder.startCount, 2);
      expect(engine.isRunning, isTrue);
      expect(result.transcript.transcript, isNotEmpty);
      await engine.stop();
    });

    test('a frozen stream that cannot be restarted ends capture', () async {
      final recorder = _KillableRecorder()..restartThrows = true;
      final engine = _buildEngine(tmpDir: tmpDir, recorder: recorder);
      await engine.start();
      recorder.freezeData();

      await expectLater(engine.runOnce(), throwsA(isA<StateError>()));

      expect(engine.isRunning, isFalse);
      expect(recorder.startCount, 2);
    });

    test('the log names which of the two freeze modes was detected', () async {
      final staleLogs = _captureDebugPrint();
      final frozen = _KillableRecorder();
      final frozenEngine = _buildEngine(tmpDir: tmpDir, recorder: frozen);
      await frozenEngine.start();
      frozen.freezeData();
      await frozenEngine.runOnce();
      await frozenEngine.stop();

      expect(staleLogs.join('\n'), contains('data-stale'));
      expect(staleLogs.join('\n'), isNot(contains('flag-dead')));

      final deadLogs = _captureDebugPrint();
      final dead = _KillableRecorder();
      final deadEngine = _buildEngine(tmpDir: tmpDir, recorder: dead);
      await deadEngine.start();
      dead.killStream();
      await deadEngine.runOnce();
      await deadEngine.stop();

      expect(deadLogs.join('\n'), contains('flag-dead'));
      expect(deadLogs.join('\n'), isNot(contains('data-stale')));
    });

    test('an unrecoverable stream on a TIMER cycle stops capture without '
        'escaping the tick', () async {
      final recorder = _KillableRecorder()..restartThrows = true;
      final engine = _buildEngine(
        tmpDir: tmpDir,
        recorder: recorder,
        cycleInterval: const Duration(milliseconds: 50),
      );
      await engine.start();
      recorder.killStream();

      // The tick's own catch is the "never crash the loop" convention; the
      // test failing on an unhandled async error is the assertion that it
      // still holds on this path.
      await _quiesceCount(() => recorder.startCount,
          pollInterval: const Duration(milliseconds: 60));

      expect(engine.isRunning, isFalse);
      expect(recorder.startCount, 2);
    });
  });

  // The dispatcher's slot is released by inference completion, a 15-minute hang
  // escape, and the engine calling `reset()` at capture start and stop. Only
  // the third is the ENGINE's, and it is the one that matters for a session
  // whose previous run left an inference detached on the device: without it
  // the new session would open with the LLM already locked out. The dispatcher
  // unit tests cover `reset()` itself; these cover the wiring, end to end
  // through `start()`/`stop()`/`runOnce()`.
  //
  // The parked inference is never answered until teardown, so the slot stays
  // held for real rather than by simulation, and the 1 ms timeout is only
  // there so `runOnce` returns at all: a future that never completes always
  // loses that race, so there is nothing to flake on.
  group('DetectionEngine resets the single-flight LLM slot', () {
    ComprehensionDispatcher parkedDispatcher(_ParkedLlm llm) =>
        ComprehensionDispatcher(
          llmClassify: llm.call,
          llmTimeout: const Duration(milliseconds: 1),
        );

    test('stop() then start() lets the next cycle reach the LLM again',
        () async {
      final llm = _ParkedLlm();
      addTearDown(llm.answerAll);
      final engine = _buildEngine(
        tmpDir: tmpDir,
        dispatcher: parkedDispatcher(llm),
        micAlreadyGranted: true,
      );

      await engine.start();
      final first = await engine.runOnce();
      expect(llm.calls, 1);
      expect(first.classification.reason, reasonLlmTimeout,
          reason: 'the inference was started and is still running');

      // Still held: the gate is doing its job while the session runs.
      final second = await engine.runOnce();
      expect(llm.calls, 1);
      expect(second.classification.reason, reasonLlmBusy);

      await engine.stop();
      expect(await engine.start(), isA<StartedOk>());

      final third = await engine.runOnce();
      expect(llm.calls, 2,
          reason: 'a fresh session must not inherit the old slot');
      expect(third.classification.reason, reasonLlmTimeout,
          reason: 'llm_busy here would mean the slot was never reset');
      await engine.stop();
    });

    test('stop() alone frees it, in the same teardown that releases the model',
        () async {
      // `stop()` calls `GemmaClassifier.release()`, which is exactly what can
      // orphan the platform reply of an inference detached across it. So stop
      // is the moment the slot is most likely to be held by something that
      // will never report back.
      final llm = _ParkedLlm();
      addTearDown(llm.answerAll);
      final dispatcher = parkedDispatcher(llm);
      final engine = _buildEngine(tmpDir: tmpDir, dispatcher: dispatcher);

      await engine.start();
      await engine.runOnce();
      expect(llm.calls, 1);

      await engine.stop();

      // Asked directly, because `runOnce` throws once the engine is stopped:
      // a slot still held would answer llm_busy without calling the LLM.
      final afterStop =
          await dispatcher.classify(SttResult(transcript: 'Hä? Was?', latencyMs: 0));
      expect(llm.calls, 2, reason: 'stop() must have freed the slot');
      expect(afterStop.reason, reasonLlmTimeout);
    });

    test('start() alone frees a slot held from before the session', () async {
      // What a previous session's detached inference leaves behind. Set up
      // through the dispatcher rather than through a stopped engine, because
      // `stop()` would already have cleared it: this isolates `start()`.
      final llm = _ParkedLlm();
      addTearDown(llm.answerAll);
      final dispatcher = parkedDispatcher(llm);
      final engine = _buildEngine(tmpDir: tmpDir, dispatcher: dispatcher);

      final stale =
          await dispatcher.classify(SttResult(transcript: 'Hä? Was?', latencyMs: 0));
      expect(stale.reason, reasonLlmTimeout);
      expect(llm.calls, 1);

      await engine.start();

      final first = await engine.runOnce();
      expect(llm.calls, 2,
          reason: 'start() must open the session with a free slot');
      expect(first.classification.reason, reasonLlmTimeout);
      await engine.stop();
    });
  });

  // DetectionEngine.production sizes its buffer, snippet window, and STT
  // spec from an AppSettings snapshot. These
  // tests construct the engine only — `.production()` builds real but
  // inert plugin wrappers (AudioRecorder(), MicPermission(), SttModelStore(),
  // ...) whose constructors never touch a platform channel, so no fake
  // wiring is needed as long as `.start()` is never called.
  group('DetectionEngine.production settings wiring', () {
    test('carries the settings snapshot it was constructed with', () {
      const settings = AppSettings(
        nuiPersistenceEnabled: true,
        rollingWindowSeconds: 300,
      );
      final engine = DetectionEngine.production(settings: settings);
      expect(engine.settings, same(settings));
    });

    // The sizing rule is max(rolling, retrospect + maxJudged + 120 s of
    // capture-lag headroom): the
    // rolling setting is a floor, and the capture arithmetic is the other
    // floor. maxJudged is 2x the chunk window.
    test('buffer window follows the rolling setting when it is the larger: '
        '(300, 120, chunk 30) stays 300 s', () {
      // 120 + 60 + 120 = 300 s of capture need, and 300 s of rolling window.
      final engine = DetectionEngine.production(
        settings: const AppSettings(
          nuiPersistenceEnabled: true,
          rollingWindowSeconds: 300,
          retrospectWindowSeconds: 120,
          chunkWindowSeconds: 30,
        ),
      );
      expect(engine.bufferWindow, const Duration(seconds: 300));
    });

    test('buffer window follows the capture arithmetic when it is the '
        'larger: (60, 60, chunk 30) becomes 240 s', () {
      final engine = DetectionEngine.production(
        settings: const AppSettings(
          nuiPersistenceEnabled: true,
          rollingWindowSeconds: 60,
          retrospectWindowSeconds: 60,
          chunkWindowSeconds: 30,
        ),
      );
      expect(engine.bufferWindow, const Duration(seconds: 240));
    });

    test('floor: retrospect exceeding rolling (bypassing service '
        'validation) still sizes off the retrospect window', () {
      // SettingsService never persists this combination (cross-field
      // rule keeps retrospect ≤ rolling), but AppSettings itself enforces
      // no bounds, so the engine's sizing must hold regardless of how the
      // snapshot was produced: 90 + 60 + 120 = 270 s.
      final engine = DetectionEngine.production(
        settings: const AppSettings(
          nuiPersistenceEnabled: true,
          rollingWindowSeconds: 60,
          retrospectWindowSeconds: 90,
          chunkWindowSeconds: 30,
        ),
      );
      expect(engine.bufferWindow, const Duration(seconds: 270));
    });

    test('an explicit bufferWindow param overrides the settings-derived one',
        () {
      final engine = DetectionEngine.production(
        settings: const AppSettings(
          nuiPersistenceEnabled: true,
          rollingWindowSeconds: 300,
        ),
        bufferWindow: const Duration(seconds: 90),
      );
      expect(engine.bufferWindow, const Duration(seconds: 90));
    });

    test('snippet/chunk window is threaded from settings.chunkWindowSeconds',
        () {
      final engine = DetectionEngine.production(
        settings: const AppSettings(
          nuiPersistenceEnabled: true,
          chunkWindowSeconds: 45,
        ),
      );
      expect(engine.snippetWindow, const Duration(seconds: 45));
    });

    test('sttSpec is derived from settings.sttVariant when no explicit '
        'sttSpec is given', () {
      final engine = DetectionEngine.production(
        settings: const AppSettings(
          nuiPersistenceEnabled: true,
          sttVariant: SttQuantization.q8_0,
        ),
      );
      expect(engine.sttSpec.quantization, SttQuantization.q8_0);
      // Live model is the settings default (derived so it tracks the constant).
      expect(engine.sttSpec.model, const AppSettings().sttModel);
      expect(engine.sttSpec.source, SttModelSource.publicDownload);
    });

    test('sttSpec model is derived from settings.sttModel', () {
      final engine = DetectionEngine.production(
        settings: const AppSettings(
          nuiPersistenceEnabled: true,
          sttModel: WhisperModel.tiny,
        ),
      );
      expect(engine.sttSpec.model, WhisperModel.tiny);
      // The live default (base) applies when settings leave sttModel unset.
      final dflt = DetectionEngine.production(settings: const AppSettings());
      expect(dflt.sttSpec.model, const AppSettings().sttModel);
      expect(dflt.sttSpec.model, WhisperModel.base);
    });

    test('an explicit sttSpec param overrides the settings-derived one', () {
      const explicit = SttModelSpec(
        model: WhisperModel.tiny,
        quantization: SttQuantization.fp16,
        source: SttModelSource.bundledOnly,
      );
      final engine = DetectionEngine.production(
        sttSpec: explicit,
        settings: const AppSettings(
          nuiPersistenceEnabled: true,
          sttVariant: SttQuantization.q8_0,
        ),
      );
      expect(engine.sttSpec, same(explicit));
    });
  });

  // Setting changes take effect when capture is next started.
  group('settings changes defer to the next engine construction', () {
    late Directory settingsDir;
    late SettingsService service;

    setUp(() async {
      settingsDir =
          await Directory.systemTemp.createTemp('settings_defer_test_');
      service = SettingsService(supportDirResolver: () async => settingsDir);
      // Saving on, the state these tests exercise.
      await service.update((c) => c.copyWith(nuiPersistenceEnabled: true));
    });

    tearDown(() async {
      if (await settingsDir.exists()) {
        await settingsDir.delete(recursive: true);
      }
    });

    test("an already-constructed engine's snapshot is unaffected by a later "
        'service update; a fresh construction picks up the change', () async {
      final initial = await service.load();
      final engine1 = DetectionEngine.production(settings: initial);
      // Defaults are rolling 180, retrospect 120, chunk 30, so the capture
      // arithmetic (120 + 60 + 120) sets the buffer at 300 s.
      expect(engine1.bufferWindow, const Duration(seconds: 300));

      // Simulate a settings change made while `engine1` is conceptually
      // running — e.g. the user edits the rolling window from the
      // settings screen without stopping capture.
      final updateResult = await service.update((c) => c.copyWith(
            rollingWindowSeconds: 300,
            retrospectWindowSeconds: 150,
          ));
      expect(updateResult.ok, true);

      // engine1 holds its own copy from construction time, not a live
      // reference to the service — its snapshot and derived buffer
      // window are unchanged.
      expect(engine1.settings.rollingWindowSeconds, 180);
      expect(engine1.bufferWindow, const Duration(seconds: 300));

      // The next construction from the service — what main.dart's
      // `_start()` does on every capture start — picks up the new value.
      final updated = await service.load();
      final engine2 = DetectionEngine.production(settings: updated);
      // Retrospect 150 now: 150 + 60 + 120 = 330 s, past the 300 s rolling
      // window the same update set.
      expect(engine2.bufferWindow, const Duration(seconds: 330));
    });
  });

  // The engine auto-trigger hook — a difficult classification
  // with persistence ON writes an NUI bundle via the `NuiWriter`/clock seams, outside
  // this test file's own analysis wiring so each test controls trouble/
  // persistence/span availability independently.
  group('DetectionEngine auto-trigger NUI capture', () {
    late AnalysisService analysis;

    setUp(() async {
      analysis = await _buildAnalysisService(tmpDir);
    });

    tearDown(() async {
      await analysis.dispose();
    });

    test(
        'trouble + persistence ON: captures a bundle spanning pre-context, '
        'the judged window and the STT lag, and the event carries its '
        'bundle name as NUIRef', () async {
      // The span is anchored on the judged window at both edges: a retrospect
      // window of pre-context, the judged window, and the 25 s of audio the lag
      // produced.
      final cycleTime = DateTime.utc(2100, 1, 2, 3, 0, 25);
      final audioEnd = cycleTime.subtract(const Duration(seconds: 25));
      final fakeRecorder = _FakeSpanRecorder()
        ..nextSpan = _spanRead(
          requestedLength: const Duration(seconds: 85, milliseconds: 256),
          coveredLength: const Duration(seconds: 85, milliseconds: 256),
        )
        ..capturedAtFn = () => audioEnd;
      final spyWriter = _SpyNuiWriter();

      final engine = _buildEngine(
        tmpDir: tmpDir,
        settings: const AppSettings(
          nuiPersistenceEnabled: true,
          retrospectWindowSeconds: 60,
        ),
        analysis: analysis,
        recorder: fakeRecorder,
        nuiWriter: spyWriter,
        now: () => cycleTime,
      );
      await engine.start();
      await engine.runOnce();
      await engine.stop();

      expect(spyWriter.captureCalls, 1);
      expect(spyWriter.lastTrigger, NuiTrigger.autodetected);
      // The span ends at the capture instant, so it is read at offset zero:
      // 60 s of retrospect + the 256 ms judged snippet + 25 s of lag.
      expect(fakeRecorder.lastOffsetFromNewest, Duration.zero);
      expect(fakeRecorder.lastLength,
          const Duration(seconds: 85, milliseconds: 256));

      final events = await analysis.store.events();
      expect(events, hasLength(1));
      expect(events.single.difficulty, true);
      expect(events.single.nuiRef, spyWriter.result.bundleName);
    });

    test(
        'the marked window is the classified snippet\'s audio window, not '
        'the post-STT cycle clock', () async {
      // STT and classification latency can put `cycleTime` after the judged
      // audio. Anchoring the marker there would point at the wrong window.
      final cycleTime = DateTime.utc(2100, 1, 14, 21, 0, 20);
      final audioEnd = cycleTime.subtract(const Duration(seconds: 25));
      final fakeRecorder = _FakeSpanRecorder()
        ..nextSpan = _spanRead(
          requestedLength: const Duration(seconds: 85, milliseconds: 256),
          coveredLength: const Duration(seconds: 85, milliseconds: 256),
        )
        ..capturedAtFn = () => audioEnd;
      final spyWriter = _SpyNuiWriter();

      final engine = _buildEngine(
        tmpDir: tmpDir,
        settings: const AppSettings(
          nuiPersistenceEnabled: true,
          retrospectWindowSeconds: 60,
        ),
        analysis: analysis,
        recorder: fakeRecorder,
        nuiWriter: spyWriter,
        now: () => cycleTime,
      );
      await engine.start();
      await engine.runOnce();
      await engine.stop();

      expect(spyWriter.captureCalls, 1);
      // Marker END is the snippet's audio-window end, 25 s before the clock.
      expect(spyWriter.lastMarkedEnd, audioEnd);
      // ...and START one snippet-duration earlier (4096 samples @ 16 kHz).
      const snippetDuration = Duration(milliseconds: 4096 * 1000 ~/ 16000);
      expect(spyWriter.lastMarkedStart,
          audioEnd.subtract(snippetDuration));
      // The bundle's point of time is still that same instant, NOT the
      // post-STT clock. The audio now runs 25 s past it
      // into the lag, which is why the span carries its own anchor.
      expect(spyWriter.lastPointOfTime, audioEnd);
      expect(spyWriter.lastPointOfTime, isNot(cycleTime));
      expect(spyWriter.lastSpanEndAt, cycleTime);
    });

    // With STT and classification lag longer than the covered span, reading
    // from the newest audio can omit both the marked window and its transcript.
    // Exercise the writer and reader with an invented transcript to check the
    // persisted files end to end.
    test(
        'STT lag longer than the retrospect window: the bundle is still '
        'written, and marked_window + the triggering cycle\'s line survive',
        () async {
      final cycleTime = DateTime.utc(2100, 1, 19, 0, 0, 35);
      // 35 s of STT+classify latency against a 30 s retrospect window: the
      // gap alone is longer than everything the bundle can cover.
      final audioEnd = cycleTime.subtract(const Duration(seconds: 35));
      final recorder = _bufferRecorder(windowSeconds: 120, fillSeconds: 100)
        ..capturedAtFn = () => audioEnd;
      final writer = NuiWriter(
        supportDirResolver: () async => tmpDir,
        encoder: _StubEncoder(),
      );
      final reader = NuiReader(supportDirResolver: () async => tmpDir);

      final engine = _buildEngine(
        tmpDir: tmpDir,
        settings: const AppSettings(
          nuiPersistenceEnabled: true,
          rollingWindowSeconds: 120,
          retrospectWindowSeconds: 30,
        ),
        analysis: analysis,
        recorder: recorder,
        nuiWriter: writer,
        now: () => cycleTime,
        llmReply: 'TROUBLE: "Kannst du das bitte wiederholen?"',
        transcribe:
            ({required model, required audioPath, required language}) async =>
                'Der Bus fährt bald. Kannst du das bitte wiederholen?',
      );
      await engine.start();
      await engine.runOnce();
      await engine.stop();

      final names = await writer.listBundleNames();
      expect(names, hasLength(1), reason: 'the bundle must still be written');
      final detail = await reader.readNui(names.single);

      // The DIRECTORY NAME is the trigger's point of time too, not the
      // writer's clock at write time. The
      // NUIs LIST derives its row time from this name and the DETAIL
      // reads `point_of_time` out of the snapshot; with the writer's own
      // "now" they would disagree by the whole 35 s STT lag.
      expect(names.single, '21000119T000000Z-autodetected');

      // The persisted span runs from a full retrospect window before the
      // judged snippet to the capture instant, unclamped, because the buffer
      // holds 100 s: 30 s of pre-context + 256 ms judged + 35 s of lag.
      final span = detail.snapshot['span']! as Map<String, Object?>;
      expect(span['covered_offset_ms'], 0);
      expect(span['covered_length_ms'], 65256);
      expect(span['clamped'], isFalse);
      // `point_of_time` for an auto bundle IS the classified snippet's end.
      expect(detail.snapshot['point_of_time'],
          audioEnd.toUtc().toIso8601String());

      // The marked window is present, one retrospect window into the audio,
      // with the lag's 35 s behind it. It is the snippet-duration wide
      // (4096 samples @ 16 kHz = 256 ms).
      const snippetDuration = Duration(milliseconds: 4096 * 1000 ~/ 16000);
      expect(detail.markedWindow, isNotNull,
          reason: 'the old anchor omitted marked_window entirely here');
      expect(detail.markedWindow!.start, const Duration(seconds: 30));
      expect(detail.markedWindow!.end,
          const Duration(seconds: 30) + snippetDuration);

      // ...and the cycle that triggered the bundle is in its provisional
      // transcript, which the old anchor sliced away with the same gap.
      expect(detail.transcriptIsProvisional, isTrue);
      expect(detail.transcriptText,
          contains('Der Bus fährt bald. Kannst du das bitte wiederholen?'));
    });

    test(
        'the judged audio already rolled out of the buffer: no bundle rather '
        'than one covering none of the marked window', () async {
      final cycleTime = DateTime.utc(2100, 1, 19, 0, 0, 0);
      // The classified snippet ended 50 s ago but the buffer only holds 40 s
      // nothing of what was judged is left to persist.
      final audioEnd = cycleTime.subtract(const Duration(seconds: 50));
      final recorder = _bufferRecorder(fillSeconds: 40)
        ..capturedAtFn = () => audioEnd;
      final spyWriter = _SpyNuiWriter();

      final engine = _buildEngine(
        tmpDir: tmpDir,
        settings: const AppSettings(
          nuiPersistenceEnabled: true,
          rollingWindowSeconds: 60,
          retrospectWindowSeconds: 30,
        ),
        analysis: analysis,
        recorder: recorder,
        nuiWriter: spyWriter,
        now: () => cycleTime,
      );
      await engine.start();
      await engine.runOnce();
      await engine.stop();

      expect(spyWriter.captureCalls, 0);
      final events = await analysis.store.events();
      expect(events, hasLength(1));
      expect(events.single.difficulty, true);
      expect(events.single.nuiRef, isNull);
    });

    test('persistence OFF: no capture call, event persisted without a ref',
        () async {
      final fakeRecorder = _FakeSpanRecorder()
        ..nextSpan = _spanRead(
          requestedLength: const Duration(seconds: 60),
          coveredLength: const Duration(seconds: 60),
        );
      final spyWriter = _SpyNuiWriter();

      final engine = _buildEngine(
        tmpDir: tmpDir,
        settings: const AppSettings(
          retrospectWindowSeconds: 60,
          nuiPersistenceEnabled: false,
        ),
        analysis: analysis,
        recorder: fakeRecorder,
        nuiWriter: spyWriter,
      );
      await engine.start();
      await engine.runOnce();
      await engine.stop();

      expect(spyWriter.captureCalls, 0);
      final events = await analysis.store.events();
      expect(events, hasLength(1));
      expect(events.single.difficulty, true);
      expect(events.single.nuiRef, isNull);
    });

    test('trouble == false: no capture call even with persistence ON',
        () async {
      final fakeRecorder = _FakeSpanRecorder()
        ..nextSpan = _spanRead(
          requestedLength: const Duration(seconds: 60),
          coveredLength: const Duration(seconds: 60),
        );
      final spyWriter = _SpyNuiWriter();

      final engine = _buildEngine(
        tmpDir: tmpDir,
        settings: const AppSettings(
          nuiPersistenceEnabled: true,
          retrospectWindowSeconds: 60,
        ),
        analysis: analysis,
        recorder: fakeRecorder,
        nuiWriter: spyWriter,
        llmReply: 'CLEAR',
        transcribe: ({required model, required audioPath, required language}) async =>
            'Schönes Wetter heute.',
      );
      await engine.start();
      await engine.runOnce();
      await engine.stop();

      expect(spyWriter.captureCalls, 0);
      final events = await analysis.store.events();
      expect(events, hasLength(1));
      expect(events.single.difficulty, false);
      expect(events.single.nuiRef, isNull);
    });

    test(
        'writer throwing: the pipeline cycle still completes and the event '
        'is persisted without a ref', () async {
      final fakeRecorder = _FakeSpanRecorder()
        ..nextSpan = _spanRead(
          requestedLength: const Duration(seconds: 60),
          coveredLength: const Duration(seconds: 60),
        );
      final spyWriter = _SpyNuiWriter()..shouldThrow = true;

      final engine = _buildEngine(
        tmpDir: tmpDir,
        settings: const AppSettings(
          nuiPersistenceEnabled: true,
          retrospectWindowSeconds: 60,
        ),
        analysis: analysis,
        recorder: fakeRecorder,
        nuiWriter: spyWriter,
      );
      await engine.start();
      final result = await engine.runOnce();
      await engine.stop();

      expect(spyWriter.captureCalls, 1);
      expect(result.analysis, isNotNull);
      final events = await analysis.store.events();
      expect(events, hasLength(1));
      expect(events.single.difficulty, true);
      expect(events.single.nuiRef, isNull);
    });

    test(
        'recorder without span-read support: no bundle, event persisted '
        'without a ref', () async {
      final spyWriter = _SpyNuiWriter();

      final engine = _buildEngine(
        tmpDir: tmpDir,
        settings: const AppSettings(
          nuiPersistenceEnabled: true,
          retrospectWindowSeconds: 60,
        ),
        analysis: analysis,
        // Default recorder (_NoopRecorder) does not implement
        // SpanReadableSource — exercises the capability-check branch.
        nuiWriter: spyWriter,
      );
      await engine.start();
      await engine.runOnce();
      await engine.stop();

      expect(spyWriter.captureCalls, 0);
      final events = await analysis.store.events();
      expect(events.single.nuiRef, isNull);
    });

    test(
        'transcript/SNR logs accumulate per cycle; only covered-window '
        'entries are passed to capture', () async {
      var clock = DateTime.utc(2100, 1, 2, 3, 0, 0);
      final fakeRecorder = _FakeSpanRecorder()
        ..nextSpan = _spanRead(
          requestedLength: const Duration(seconds: 30),
          coveredLength: const Duration(seconds: 30),
        )
        // Stamp each snippet's audio-window END at the cycle's fake-clock
        // instant, so the transcript line windows are pinned to
        // the same clock the covered span is anchored on. The window is only
        // ~256 ms wide (the 4096-sample analysis snippet), far smaller than
        // the 30 s covered spans below, so overlap membership tracks the end.
        ..capturedAtFn = () => clock;
      final spyWriter = _SpyNuiWriter();
      var cycle = 0;

      final engine = _buildEngine(
        tmpDir: tmpDir,
        settings: const AppSettings(
          nuiPersistenceEnabled: true,
          retrospectWindowSeconds: 30,
        ),
        analysis: analysis,
        recorder: fakeRecorder,
        nuiWriter: spyWriter,
        now: () => clock,
        // Every cycle's transcript carries the same trouble cue, so the
        // quote is present in all of them and the verdict survives both the
        // existence and the trouble-bearing evidence gate.
        llmReply: 'TROUBLE: "Wie bitte?"',
        transcribe:
            ({required model, required audioPath, required language}) async {
          final text = 'Wie bitte? line$cycle';
          cycle++;
          return text;
        },
      );
      await engine.start();

      // Cycle 1 at t=0: only 'line0' has been logged.
      await engine.runOnce();
      expect(spyWriter.lastTranscriptLines!.map((l) => l.text),
          ['Wie bitte? line0']);
      expect(spyWriter.lastSnrSeries, hasLength(1));

      // Cycle 2 at t=10s: covered window [t-20s, t+10s] — both entries
      // still fall inside it.
      clock = clock.add(const Duration(seconds: 10));
      await engine.runOnce();
      expect(spyWriter.lastTranscriptLines!.map((l) => l.text),
          ['Wie bitte? line0', 'Wie bitte? line1']);
      expect(spyWriter.lastSnrSeries, hasLength(2));

      // Cycle 3 at t=40s: covered window [t+10s, t+40s] — 'line0' (t=0)
      // now falls before the window and is excluded.
      clock = clock.add(const Duration(seconds: 30));
      await engine.runOnce();
      expect(spyWriter.lastTranscriptLines!.map((l) => l.text),
          ['Wie bitte? line1', 'Wie bitte? line2']);
      expect(spyWriter.lastSnrSeries, hasLength(2));

      await engine.stop();
    });

    // A line recognized after a capture's covered end is still included when
    // its audio window overlaps the span. A manual flag can cover audio that
    // ends before the later recognition instant.
    test(
        'a line recognized after the covered end is captured when its audio '
        'window overlaps the span', () async {
      final analysis = await _buildAnalysisService(tmpDir);
      addTearDown(analysis.dispose);
      final spyWriter = _SpyNuiWriter();
      final anchor = DateTime.utc(2100, 1, 3, 3, 0, 0);
      // Audio captured 15 s before the flag anchor; its recognition, though,
      // only lands at `anchor` (post-STT). The manual flag's covered span is
      // [anchor − 20 s, anchor − 10 s] — audio inside it, the late
      // recognition instant (anchor) outside it.
      final audioEnd = anchor.subtract(const Duration(seconds: 15));
      final recorder = _bufferRecorder(fillSeconds: 40)
        ..capturedAtFn = () => audioEnd;

      final engine = _buildEngine(
        tmpDir: tmpDir,
        recorder: recorder,
        settings: const AppSettings(
            nuiPersistenceEnabled: true,
            rollingWindowSeconds: 60, retrospectWindowSeconds: 10),
        analysis: analysis,
        nuiWriter: spyWriter,
        now: () => anchor,
        // Classify not-difficult so this cycle only populates the transcript
        // log — no auto-trigger bundle; the manual flag is the only capture.
        llmReply: 'CLEAR',
        transcribe:
            ({required model, required audioPath, required language}) async =>
                'past audio line',
      );
      await engine.start();
      // One cycle: its snippet audio window ends at `audioEnd`, but its
      // post-STT completion time is `anchor`.
      await engine.runOnce();
      expect(spyWriter.captureCalls, 0);

      final session = engine.beginFlagReview()!;
      await session.confirmAt(const Duration(seconds: 30));
      await engine.stop();

      expect(spyWriter.captureCalls, 1);
      expect(spyWriter.lastTrigger, NuiTrigger.manualflag);
      expect(spyWriter.lastPointOfTime,
          anchor.subtract(const Duration(seconds: 10)));
      // The line is present — sliced in by its audio window (ends at
      // anchor − 15 s, inside the covered span), NOT dropped by the late
      // recognition instant (anchor, after the covered end).
      final captured = spyWriter.lastTranscriptLines!;
      expect(captured.map((l) => l.text), contains('past audio line'));
      final line = captured.firstWhere((l) => l.text == 'past audio line');
      expect(line.end, audioEnd);
      expect(line.start, audioEnd.subtract(const Duration(milliseconds: 256)));
    });

    test('a manual flag counts the cues of the lines its bundle covers',
        () async {
      final analysis = await _buildAnalysisService(tmpDir);
      addTearDown(analysis.dispose);
      final spyWriter = _SpyNuiWriter();
      final anchor = DateTime.utc(2100, 1, 3, 3, 0, 0);
      final recorder = _bufferRecorder(fillSeconds: 40)
        ..capturedAtFn = () => anchor.subtract(const Duration(seconds: 15));
      final engine = _buildEngine(
        tmpDir: tmpDir,
        recorder: recorder,
        settings: const AppSettings(
            nuiPersistenceEnabled: true,
            rollingWindowSeconds: 60, retrospectWindowSeconds: 10),
        analysis: analysis,
        nuiWriter: spyWriter,
        now: () => anchor,
        llmReply: 'CLEAR',
        transcribe:
            ({required model, required audioPath, required language}) async =>
                'Hä? Wie bitte?',
      );
      await engine.start();
      await engine.runOnce();
      final session = engine.beginFlagReview()!;
      await session.confirmAt(const Duration(seconds: 30));
      await engine.stop();

      expect(spyWriter.lastTrigger, NuiTrigger.manualflag);
      expect(spyWriter.lastSeverity, nuiSeverityOf(2, spyWriter.lastRmsDbfs));
    });

    // After a
    // successful auto-trigger bundle capture the engine prunes via the
    // writer's `enforceRetention()` and nulls the matching store refs.
    test(
        'successful auto-trigger capture runs retention and nulls the '
        'pruned bundle names\' store refs', () async {
      await analysis.store.addEvent(AnalysisEvent(
        tsMillis: 1000,
        difficulty: true,
        freqSummaryDb: List<double>.filled(8, 0.0),
        nuiRef: '20260101T000000Z-autodetected',
      ));

      final fakeRecorder = _FakeSpanRecorder()
        ..nextSpan = _spanRead(
          requestedLength: const Duration(seconds: 60),
          coveredLength: const Duration(seconds: 60),
        );
      final spyWriter = _SpyNuiWriter()
        ..retentionPruned = ['20260101T000000Z-autodetected'];

      final engine = _buildEngine(
        tmpDir: tmpDir,
        settings: const AppSettings(
          nuiPersistenceEnabled: true,
          retrospectWindowSeconds: 60,
        ),
        analysis: analysis,
        recorder: fakeRecorder,
        nuiWriter: spyWriter,
      );
      await engine.start();
      await engine.runOnce();
      await engine.stop();

      expect(spyWriter.enforceRetentionCalls, 1);
      final events = await analysis.store.events();
      final seeded = events.firstWhere((e) => e.tsMillis == 1000);
      expect(seeded.nuiRef, isNull);
    });

    // Retention honors the operator-configured cap
    // (settings.nuiRetentionMaxBundles) rather than the writer's own
    // parameter default.
    test('successful capture passes the configured retention cap to the writer',
        () async {
      final fakeRecorder = _FakeSpanRecorder()
        ..nextSpan = _spanRead(
          requestedLength: const Duration(seconds: 60),
          coveredLength: const Duration(seconds: 60),
        );
      final spyWriter = _SpyNuiWriter();

      final engine = _buildEngine(
        tmpDir: tmpDir,
        settings: const AppSettings(
          nuiPersistenceEnabled: true,
          retrospectWindowSeconds: 60,
          nuiRetentionMaxBundles: 200,
        ),
        analysis: analysis,
        recorder: fakeRecorder,
        nuiWriter: spyWriter,
      );
      await engine.start();
      await engine.runOnce();
      await engine.stop();

      expect(spyWriter.enforceRetentionCalls, 1);
      expect(spyWriter.lastRetentionCap, 200);
      // ...and the pass is told to spare the bundle this very capture wrote.
      // A bundle is named by its point of time, so "oldest" is not "least
      // recently written": without this the engine could hand the event an
      // `incident_ref` its own retention pass had already deleted.
      expect(spyWriter.lastRetentionKeep, spyWriter.result.bundleName);
    });
  });

  // An auto bundle's audio covers the
  // retrospect window BEFORE the judged window, the WHOLE judged window, and
  // the audio after it up to the capture instant (capped). The old span lost
  // both ends: a long lag rolled the judged window's start out of the buffer
  // and left no pre-context, and a bundle ending at the judged window dropped
  // the trouble that continued past it.
  group('DetectionEngine NUI bundle audio window', () {
    late AnalysisService analysis;

    setUp(() async {
      analysis = await _buildAnalysisService(tmpDir);
    });

    tearDown(() async {
      await analysis.dispose();
    });

    test(
        'the ring buffer holds the retrospect window, the longest judged '
        'window and a capture-lag headroom', () {
      // Rolling 120, retrospect 60, chunk 30 (judged window at most 60 s).
      // 60 + 60 + 120 = 240 s.
      final engine = DetectionEngine.production(
        settings: const AppSettings(
          nuiPersistenceEnabled: true,
          rollingWindowSeconds: 120,
          retrospectWindowSeconds: 60,
          chunkWindowSeconds: 30,
        ),
      );
      expect(engine.bufferWindow, const Duration(seconds: 240));
    });

    test('the rolling-window setting still wins when it is the larger one',
        () {
      // 400 s of rolling buffer against 60 + 60 + 120 = 240 s of capture
      // need: the operator's setting is the floor, never the ceiling.
      final engine = DetectionEngine.production(
        settings: const AppSettings(
          nuiPersistenceEnabled: true,
          rollingWindowSeconds: 400,
          retrospectWindowSeconds: 60,
          chunkWindowSeconds: 30,
        ),
      );
      expect(engine.bufferWindow, const Duration(seconds: 400));
    });

    test('the buffer never exceeds the ring buffer\'s own ceiling', () {
      // 600 + 120 + 120 = 840 s of arithmetic against a buffer that refuses
      // anything over 600 s. Reachable from the settings bounds alone
      // (rolling 600, retrospect ≤ rolling, chunk 60), so it must clamp
      // rather than throw at capture start.
      final engine = DetectionEngine.production(
        settings: const AppSettings(
          nuiPersistenceEnabled: true,
          rollingWindowSeconds: 600,
          retrospectWindowSeconds: 600,
          chunkWindowSeconds: 60,
        ),
      );
      expect(engine.bufferWindow, RingBuffer.maxWindow);
    });

    test(
        'the span request reaches a retrospect window before the judged '
        'window and forward to the capture instant', () async {
      final cycleTime = DateTime.utc(2026, 1, 15, 8, 0, 40);
      // 40 s of STT+LLM lag: all of it is audio that exists in the buffer
      // and used to be thrown away.
      final audioEnd = cycleTime.subtract(const Duration(seconds: 40));
      const snippetDuration = Duration(milliseconds: 4096 * 1000 ~/ 16000);
      final fakeRecorder = _FakeSpanRecorder()
        ..nextSpan = _spanRead(
          requestedLength: const Duration(seconds: 100, milliseconds: 256),
          coveredLength: const Duration(seconds: 100, milliseconds: 256),
        )
        ..capturedAtFn = () => audioEnd;
      final spyWriter = _SpyNuiWriter();

      final engine = _buildEngine(
        tmpDir: tmpDir,
        settings: const AppSettings(
          nuiPersistenceEnabled: true,
          retrospectWindowSeconds: 60,
        ),
        analysis: analysis,
        recorder: fakeRecorder,
        nuiWriter: spyWriter,
        now: () => cycleTime,
      );
      await engine.start();
      await engine.runOnce();
      await engine.stop();

      // The span ENDS at the capture instant now, so it is read at offset
      // zero, and it is long enough for pre-context + judged + post-context.
      expect(fakeRecorder.lastOffsetFromNewest, Duration.zero);
      expect(fakeRecorder.lastLength,
          const Duration(seconds: 60) + snippetDuration + const Duration(seconds: 40));
      // The bundle is still named and stamped at the judged window's end;
      // only the span anchor moved to the span's own end.
      expect(spyWriter.lastPointOfTime, audioEnd);
      expect(spyWriter.lastSpanEndAt, cycleTime);
      expect(spyWriter.lastMarkedEnd, audioEnd);
      expect(spyWriter.lastMarkedStart, audioEnd.subtract(snippetDuration));
    });

    test('post-trigger audio is capped at maxPostTriggerSeconds', () async {
      expect(DetectionEngine.maxPostTriggerSeconds, 90);
      final cycleTime = DateTime.utc(2026, 1, 15, 8, 2, 30);
      // A 150 s lag is past anything the pipeline can produce (a 60 s decode
      // plus the LLM), so it exercises the cap rather than the lag.
      final audioEnd = cycleTime.subtract(const Duration(seconds: 150));
      const snippetDuration = Duration(milliseconds: 4096 * 1000 ~/ 16000);
      final fakeRecorder = _FakeSpanRecorder()
        ..nextSpan = _spanRead(
          requestedOffset: const Duration(seconds: 60),
          requestedLength: const Duration(seconds: 150, milliseconds: 256),
          coveredOffset: const Duration(seconds: 60),
          coveredLength: const Duration(seconds: 150, milliseconds: 256),
        )
        ..capturedAtFn = () => audioEnd;
      final spyWriter = _SpyNuiWriter();

      final engine = _buildEngine(
        tmpDir: tmpDir,
        settings: const AppSettings(
          nuiPersistenceEnabled: true,
          retrospectWindowSeconds: 60,
        ),
        analysis: analysis,
        recorder: fakeRecorder,
        nuiWriter: spyWriter,
        now: () => cycleTime,
      );
      await engine.start();
      await engine.runOnce();
      await engine.stop();

      // 150 s of lag, 90 s of it captured: the span stops 60 s short of the
      // newest sample instead of running to it.
      expect(fakeRecorder.lastOffsetFromNewest, const Duration(seconds: 60));
      expect(fakeRecorder.lastLength,
          const Duration(seconds: 60) + snippetDuration + const Duration(seconds: 90));
      expect(spyWriter.lastSpanEndAt,
          audioEnd.add(const Duration(seconds: 90)));
      expect(spyWriter.lastPointOfTime, audioEnd);
    });

    // A long-lag fire end to end through the REAL writer and reader: judged
    // window 60 s, lag 75 s, retrospect 60 s. On a buffer sized
    // max(rolling, retrospect) the first 15 s of the judged window would
    // already have rolled out and the bundle would hold no pre-context, so
    // the trigger phrase could be missing from it.
    test(
        'a 75 s lag: the whole judged window, a full retrospect window of '
        'pre-context and the post-trigger audio are all in the bundle',
        () async {
      const settings = AppSettings(
        nuiPersistenceEnabled: true,
        rollingWindowSeconds: 120,
        retrospectWindowSeconds: 60,
        chunkWindowSeconds: 30,
      );
      // The buffer the production wiring would build for these settings -
      // derived, not hard-coded, so this test moves with the sizing rule.
      final bufferWindow =
          DetectionEngine.production(settings: settings).bufferWindow!;
      final cycleTime = DateTime.utc(2100, 1, 15, 12, 1, 15);
      final audioEnd = cycleTime.subtract(const Duration(seconds: 75));
      final recorder = _bufferRecorder(
        windowSeconds: bufferWindow.inSeconds,
        fillSeconds: bufferWindow.inSeconds,
        judgedSeconds: 60,
      )..capturedAtFn = () => audioEnd;
      final writer = NuiWriter(
        supportDirResolver: () async => tmpDir,
        encoder: _StubEncoder(),
      );
      final reader = NuiReader(supportDirResolver: () async => tmpDir);

      final engine = _buildEngine(
        tmpDir: tmpDir,
        settings: settings,
        analysis: analysis,
        recorder: recorder,
        nuiWriter: writer,
        now: () => cycleTime,
      );
      await engine.start();
      await engine.runOnce();
      await engine.stop();

      final names = await writer.listBundleNames();
      expect(names, hasLength(1));
      // point_of_time and the directory name stay at the judged window's end.
      expect(names.single, '21000115T120000Z-autodetected');
      final detail = await reader.readNui(names.single);
      expect(detail.snapshot['point_of_time'],
          audioEnd.toUtc().toIso8601String());

      final span = detail.snapshot['span']! as Map<String, Object?>;
      // 60 s of pre-context + 60 s judged + 75 s of post-trigger audio.
      expect(span['requested_offset_ms'], 0);
      expect(span['requested_length_ms'], 195000);
      expect(span['covered_offset_ms'], 0);
      expect(span['covered_length_ms'], 195000);
      expect(span['clamped'], isFalse);

      // The judged window sits WHOLE inside the bundle, one retrospect
      // window in, with the lag's audio behind it.
      expect(detail.markedWindow, isNotNull);
      expect(detail.markedWindow!.start, const Duration(seconds: 60));
      expect(detail.markedWindow!.end, const Duration(seconds: 120));
    });

    test(
        'pre-context is clamped to what the buffer holds, and the judged '
        'window stays whole', () async {
      const settings = AppSettings(
        nuiPersistenceEnabled: true,
        rollingWindowSeconds: 120,
        retrospectWindowSeconds: 60,
        chunkWindowSeconds: 30,
      );
      final cycleTime = DateTime.utc(2026, 1, 15, 9, 0, 5);
      final audioEnd = cycleTime.subtract(const Duration(seconds: 5));
      // Only 40 s of capture so far: there is no 60 s of pre-context to be
      // had, and the bundle must say so rather than pretend.
      final recorder = _bufferRecorder(
        windowSeconds: 240,
        fillSeconds: 40,
        judgedSeconds: 10,
      )..capturedAtFn = () => audioEnd;
      final writer = NuiWriter(
        supportDirResolver: () async => tmpDir,
        encoder: _StubEncoder(),
      );
      final reader = NuiReader(supportDirResolver: () async => tmpDir);

      final engine = _buildEngine(
        tmpDir: tmpDir,
        settings: settings,
        analysis: analysis,
        recorder: recorder,
        nuiWriter: writer,
        now: () => cycleTime,
      );
      await engine.start();
      await engine.runOnce();
      await engine.stop();

      final names = await writer.listBundleNames();
      expect(names, hasLength(1));
      final detail = await reader.readNui(names.single);
      final span = detail.snapshot['span']! as Map<String, Object?>;
      expect(span['requested_length_ms'], 75000);
      expect(span['covered_length_ms'], 40000);
      expect(span['clamped'], isTrue);
      // 25 s of pre-context instead of 60, the 10 s judged window whole,
      // and the 5 s of post-trigger audio.
      expect(detail.markedWindow!.start, const Duration(seconds: 25));
      expect(detail.markedWindow!.end, const Duration(seconds: 35));
    });

    test(
        'a judged window only partly left in the buffer is still captured, '
        'and the short coverage is logged', () async {
      final logs = _captureDebugPrint();
      const settings = AppSettings(
        nuiPersistenceEnabled: true,
        rollingWindowSeconds: 120,
        retrospectWindowSeconds: 60,
        chunkWindowSeconds: 30,
      );
      final cycleTime = DateTime.utc(2026, 1, 15, 9, 30, 5);
      final audioEnd = cycleTime.subtract(const Duration(seconds: 5));
      // 20 s of buffer content against a 30 s judged window: the first 15 s
      // of what was judged is gone, the rest is not.
      final recorder = _bufferRecorder(
        windowSeconds: 240,
        fillSeconds: 20,
        judgedSeconds: 30,
      )..capturedAtFn = () => audioEnd;
      final spyWriter = _SpyNuiWriter();

      final engine = _buildEngine(
        tmpDir: tmpDir,
        settings: settings,
        analysis: analysis,
        recorder: recorder,
        nuiWriter: spyWriter,
        now: () => cycleTime,
      );
      await engine.start();
      await engine.runOnce();
      await engine.stop();

      expect(spyWriter.captureCalls, 1,
          reason: 'partial judged audio is still worth a bundle');
      expect(
        logs.where((l) => l.contains('judged window')),
        isNotEmpty,
        reason: 'short coverage must be visible after the fact',
      );
      final events = await analysis.store.events();
      expect(events.single.nuiRef, spyWriter.result.bundleName);
    });

    test('a manual flag gets no post-context and no separate span anchor',
        () async {
      final anchor = DateTime.utc(2026, 1, 15, 10, 0, 0);
      final recorder = _bufferRecorder(fillSeconds: 40)
        ..capturedAtFn = () => anchor;
      final spyWriter = _SpyNuiWriter();

      final engine = _buildEngine(
        tmpDir: tmpDir,
        recorder: recorder,
        settings: const AppSettings(
          nuiPersistenceEnabled: true,
          rollingWindowSeconds: 60,
          retrospectWindowSeconds: 30,
        ),
        analysis: analysis,
        nuiWriter: spyWriter,
        now: () => anchor,
      );
      await engine.start();
      final session = engine.beginFlagReview()!;
      // The snapshot covers the 40 s of content; flag 10 s before its end.
      await session.confirmAt(const Duration(seconds: 30));
      await engine.stop();

      expect(spyWriter.captureCalls, 1);
      expect(spyWriter.lastTrigger, NuiTrigger.manualflag);
      // The covered window still ends at the confirmed position: a manual
      // flag marks an instant the operator chose, so there is nothing after
      // it to add.
      expect(spyWriter.lastSpanEndAt, anyOf(isNull, spyWriter.lastPointOfTime));
      expect(spyWriter.lastPointOfTime,
          anchor.subtract(const Duration(seconds: 10)));
      expect(spyWriter.lastSpan!.requestedLength,
          const Duration(seconds: 30));
      expect(spyWriter.lastMarkedStart, spyWriter.lastMarkedEnd);
    });
  });

  // The live speech gate. Below `minSpeechForClassify` of
  // detected speech the cycle skips STT + the classifier and persists a
  // difficulty=false event. The detector is injected via the engine's
  // `speechDetector` seam; a detector failure must fail OPEN.
  group('DetectionEngine live speech gate', () {
    late AnalysisService analysis;

    setUp(() async {
      analysis = await _buildAnalysisService(tmpDir);
    });

    tearDown(() async {
      await analysis.dispose();
    });

    test(
        'no-speech window: gate skips STT + classifier and persists a '
        'difficulty=false event with level/SNR', () async {
      final detector = FakeSpeechRegionDetector(const <SpeechRegion>[]);
      var transcribeCalls = 0;

      final engine = _buildEngine(
        tmpDir: tmpDir,
        analysis: analysis,
        recorder: _FakeSpanRecorder(),
        speechDetector: detector,
        // Would classify DIFFICULT if the classifier ever ran — the gate must
        // bypass it, so the persisted event stays difficulty=false.
        llmReply: 'TROUBLE: "Hä?"',
        transcribe:
            ({required model, required audioPath, required language}) async {
          transcribeCalls++;
          return 'Hä? Was?';
        },
      );
      await engine.start();
      final result = await engine.runOnce();
      await engine.stop();

      // STT + classifier bypassed.
      expect(transcribeCalls, 0);
      expect(result.classification.source, sourceSpeechGated);
      expect(result.classification.trouble, false);
      expect(result.transcript.transcript, isEmpty);

      // The detector was fed the snippet as a WAV staged in the STT inbox —
      // the in-RAM-PCM → wavPath bridge the review path also uses.
      expect(detector.seenWavPaths, hasLength(1));
      expect(detector.seenWavPaths.single,
          startsWith('${tmpDir.path}/$sttInboxDirName/'));

      // difficulty=false event, source detector, with the window's level/SNR.
      final events = await analysis.store.events();
      expect(events, hasLength(1));
      expect(events.single.difficulty, false);
      expect(events.single.source, EventSource.detector);
      expect(events.single.freqSummaryDb, hasLength(8));
    });

    test(
        'a gated cycle records an EMPTY transcript line; the next classified '
        "cycle's bundle includes it, gapless", () async {
      var clock = DateTime.utc(2100, 1, 12, 3, 0, 0);
      final fakeRecorder = _FakeSpanRecorder()
        ..nextSpan = _spanRead(
          requestedLength: const Duration(seconds: 30),
          coveredLength: const Duration(seconds: 30),
        )
        ..capturedAtFn = () => clock;
      final spyWriter = _SpyNuiWriter();
      // Cycle 1: no speech (gated). Cycle 2: speech present (classified).
      final detector = _ScriptedSpeechDetector([
        const <SpeechRegion>[],
        const [SpeechRegion(start: Duration.zero, end: Duration(seconds: 3))],
      ]);
      var transcribeCalls = 0;

      final engine = _buildEngine(
        tmpDir: tmpDir,
        settings: const AppSettings(
          nuiPersistenceEnabled: true,
          retrospectWindowSeconds: 30,
        ),
        analysis: analysis,
        recorder: fakeRecorder,
        nuiWriter: spyWriter,
        speechDetector: detector,
        now: () => clock,
        // The quote must occur in THIS test's transcript AND carry a trouble
        // cue for the verdict to survive the evidence gate and auto-trigger a
        // bundle, whose covered window still reaches cycle 1's empty line.
        llmReply: 'TROUBLE: "Wie bitte?"',
        transcribe:
            ({required model, required audioPath, required language}) async {
          transcribeCalls++;
          return 'Wie bitte? real line';
        },
      );
      await engine.start();

      // Cycle 1 — gated: STT never runs, no bundle written.
      await engine.runOnce();
      expect(transcribeCalls, 0);
      expect(spyWriter.captureCalls, 0);

      // Cycle 2 — classified: STT runs, difficult → auto bundle.
      clock = clock.add(const Duration(seconds: 10));
      await engine.runOnce();
      await engine.stop();

      expect(transcribeCalls, 1);
      expect(spyWriter.captureCalls, 1);
      // The gated cycle's empty line precedes the classified cycle's real
      // line — the per-cycle history stayed gapless across the skipped cycle.
      expect(spyWriter.lastTranscriptLines!.map((l) => l.text),
          ['', 'Wie bitte? real line']);

      final events = await analysis.store.events();
      expect(events.map((e) => e.difficulty), [false, true]);
    });

    test('speech-bearing window: the full STT + classify path runs unchanged',
        () async {
      final fakeRecorder = _FakeSpanRecorder()
        ..nextSpan = _spanRead(
          requestedLength: const Duration(seconds: 60),
          coveredLength: const Duration(seconds: 60),
        );
      final detector = FakeSpeechRegionDetector(
        const [SpeechRegion(start: Duration.zero, end: Duration(seconds: 3))],
      );
      var transcribeCalls = 0;

      final engine = _buildEngine(
        tmpDir: tmpDir,
        settings: const AppSettings(
          nuiPersistenceEnabled: true,
          retrospectWindowSeconds: 60,
        ),
        analysis: analysis,
        recorder: fakeRecorder,
        speechDetector: detector,
        llmReply: 'TROUBLE: "Hä?"',
        transcribe:
            ({required model, required audioPath, required language}) async {
          transcribeCalls++;
          return 'Hä? Was?';
        },
      );
      await engine.start();
      final result = await engine.runOnce();
      await engine.stop();

      expect(transcribeCalls, 1);
      expect(result.classification.source, sourceLlm);
      expect(result.transcript.transcript, 'Hä? Was?');
      final events = await analysis.store.events();
      expect(events.single.difficulty, true);
    });

    // The reliability
    // gate's implausible-word-rate check reuses this SAME measurement rather
    // than re-detecting speech, so the engine must actually hand it to the
    // dispatcher.
    test('the speech gate measurement reaches the dispatcher as '
        'detectedSpeech', () async {
      final fakeRecorder = _FakeSpanRecorder()
        ..nextSpan = _spanRead(
          requestedLength: const Duration(seconds: 60),
          coveredLength: const Duration(seconds: 60),
        );
      final detector = FakeSpeechRegionDetector(
        const [SpeechRegion(start: Duration.zero, end: Duration(seconds: 3))],
      );
      final spyDispatcher = _SpyDispatcher(
        llmClassify: (t) async =>
            (trouble: false, latencyMs: 1, evidence: null),
      );

      final engine = _buildEngine(
        tmpDir: tmpDir,
        settings: const AppSettings(
          nuiPersistenceEnabled: true,
          retrospectWindowSeconds: 60,
        ),
        analysis: analysis,
        recorder: fakeRecorder,
        speechDetector: detector,
        dispatcher: spyDispatcher,
      );
      await engine.start();
      await engine.runOnce();
      await engine.stop();

      expect(spyDispatcher.classifyCalls, 1);
      expect(spyDispatcher.lastDetectedSpeech, const Duration(seconds: 3));
    });

    test(
        'detector failure fails OPEN: the cycle proceeds ungated (STT + '
        'classifier still run)', () async {
      final fakeRecorder = _FakeSpanRecorder()
        ..nextSpan = _spanRead(
          requestedLength: const Duration(seconds: 60),
          coveredLength: const Duration(seconds: 60),
        );
      var transcribeCalls = 0;

      final engine = _buildEngine(
        tmpDir: tmpDir,
        settings: const AppSettings(
          nuiPersistenceEnabled: true,
          retrospectWindowSeconds: 60,
        ),
        analysis: analysis,
        recorder: fakeRecorder,
        speechDetector: ThrowingSpeechRegionDetector(),
        llmReply: 'TROUBLE: "Hä?"',
        transcribe:
            ({required model, required audioPath, required language}) async {
          transcribeCalls++;
          return 'Hä? Was?';
        },
      );
      await engine.start();
      final result = await engine.runOnce();
      await engine.stop();

      // Ungated: the full path ran despite the detector throwing.
      expect(transcribeCalls, 1);
      expect(result.classification.source, sourceLlm);
      final events = await analysis.store.events();
      expect(events.single.difficulty, true);
    });
  });

  // The gate's stage → detect → clear
  // sequence runs as ONE item on the STT serial chain. `runOnce` has no tick
  // guard of its own, so two cycles CAN overlap (debug run-snippet button, a
  // manual cycle landing on a timer tick), and the inbox has a single fixed
  // `audio.wav` slot, so an unchained gate could overwrite the WAV another
  // cycle's whisper run was reading.
  group('DetectionEngine speech-gate STT serialization', () {
    // 4096 vs 8192 samples ⇒ two distinguishable staged WAV byte lengths.
    final wav1 = buildPcm16WavBytes(
        samples: _analysisReadySamples(), sampleRateHz: micSampleRateHz);
    final wav2 = buildPcm16WavBytes(
        samples: _analysisReadySamples(samples: 8192, seed: 11),
        sampleRateHz: micSampleRateHz);

    _FakeSpanRecorder alternatingRecorder() {
      var call = 0;
      return _FakeSpanRecorder()
        ..samplesFn = () => call++ == 0
            ? _analysisReadySamples()
            : _analysisReadySamples(samples: 8192, seed: 11);
    }

    test(
        "a second cycle's gate cannot stage over the WAV an in-flight "
        'transcription is reading', () async {
      final events = <String>[];
      final release = Completer<void>();
      final inboxWav = File('${tmpDir.path}/$sttInboxDirName/audio.wav');
      var parked = false;

      final engine = _buildEngine(
        tmpDir: tmpDir,
        recorder: alternatingRecorder(),
        // Speech present: both cycles pass the gate and reach whisper.
        speechDetector: _WavGateDetector(
          events: events,
          regions: const [
            SpeechRegion(start: Duration.zero, end: Duration(seconds: 3))
          ],
        ),
        transcribe:
            ({required model, required audioPath, required language}) async {
          events.add('stt:read(${await File(audioPath).length()})');
          if (!parked) {
            parked = true;
            await release.future;
          }
          // Whatever a concurrent gate staged meanwhile would show up here.
          events.add('stt:reread(${await File(audioPath).length()})');
          return 'Hä? Was?';
        },
      );
      await engine.start();

      final first = engine.runOnce();
      await _waitUntil(() => parked);
      expect(events, ['detect1:start', 'detect1:read(${wav1.length})',
          'detect1:end', 'stt:read(${wav1.length})']);

      // Cycle 2 starts while cycle 1's transcription still holds the chain.
      final second = engine.runOnce();
      await Future.delayed(const Duration(milliseconds: 50));
      expect(events.where((e) => e.startsWith('detect2')), isEmpty,
          reason: "the second cycle's gate must wait for the chain");
      expect(inboxWav.lengthSync(), wav1.length,
          reason: 'the staged WAV is still the one whisper is reading');

      release.complete();
      await Future.wait([first, second]);
      await engine.stop();

      // Whisper re-read exactly what it was handed, and only then did the
      // second cycle's gate get the slot.
      expect(events, [
        'detect1:start',
        'detect1:read(${wav1.length})',
        'detect1:end',
        'stt:read(${wav1.length})',
        'stt:reread(${wav1.length})',
        'detect2:start',
        'detect2:read(${wav2.length})',
        'detect2:end',
        'stt:read(${wav2.length})',
        'stt:reread(${wav2.length})',
      ]);
    });

    test('two overlapping gates run one after the other, each on its own WAV',
        () async {
      final events = <String>[];
      final release = Completer<void>();
      final detector = _WavGateDetector(events: events, park: release);
      var transcribeCalls = 0;

      final engine = _buildEngine(
        tmpDir: tmpDir,
        recorder: alternatingRecorder(),
        // No speech: both cycles are gated, so the gate's file activity is
        // the only thing on the chain.
        speechDetector: detector,
        transcribe:
            ({required model, required audioPath, required language}) async {
          transcribeCalls++;
          return 'Hä? Was?';
        },
      );
      await engine.start();

      final first = engine.runOnce();
      final second = engine.runOnce();
      await _waitUntil(() => detector.calls == 1);
      await Future.delayed(const Duration(milliseconds: 50));
      // Cycle 1 is parked mid-detect; cycle 2's gate has not run at all.
      expect(detector.calls, 1);

      release.complete();
      final results = await Future.wait([first, second]);
      await engine.stop();

      expect(transcribeCalls, 0);
      expect(results.map((r) => r.classification.source),
          everyElement(sourceSpeechGated));
      // Strictly serialized, and neither detect saw the other's audio: the
      // pre-fix gate staged outside the chain, so cycle 2's WAV landed in the
      // slot while cycle 1 was still parked on it.
      expect(events, [
        'detect1:start',
        'detect1:read(${wav1.length})',
        'detect1:end',
        'detect2:start',
        'detect2:read(${wav2.length})',
        'detect2:end',
      ]);
      // The gate leaves the inbox as it found it.
      expect(
          Directory('${tmpDir.path}/$sttInboxDirName').listSync(), isEmpty);
    });
  });

  // A cycle stopped before
  // any classifier ran records WHICH gate stopped it on its persisted event,
  // separately from the writer-attribution `source`. Without this the two
  // suppression paths are indistinguishable in stored data from an ordinary
  // detector write.
  group('DetectionEngine persists the gate that stopped a cycle', () {
    late AnalysisService analysis;

    setUp(() async {
      analysis = await _buildAnalysisService(tmpDir);
    });

    tearDown(() async {
      await analysis.dispose();
    });

    test('a speech-gated cycle persists gate_reason speech_gated', () async {
      final engine = _buildEngine(
        tmpDir: tmpDir,
        analysis: analysis,
        recorder: _FakeSpanRecorder(),
        speechDetector: FakeSpeechRegionDetector(const <SpeechRegion>[]),
      );
      await engine.start();
      final result = await engine.runOnce();
      await engine.stop();

      expect(result.classification.source, sourceSpeechGated);
      final event = (await analysis.store.events()).single;
      expect(event.gateReason, GateReason.speechGated);
      // Writer attribution is untouched: a gated cycle is still a detector
      // write, and the guard protecting an operator's label is unaffected.
      expect(event.source, EventSource.detector);
      expect(event.difficulty, isFalse);
    });

    test('a reliability-gated cycle persists gate_reason transcript_unreliable',
        () async {
      // Enough speech to pass the live gate, then a decoder repetition loop:
      // the dispatcher's reliability gate stops the cycle after STT and
      // before either classifier. Three repeats, not a question-terminated
      // doublet (the reliability gate exempts only a
      // run of exactly two), so this stays a loop.
      final engine = _buildEngine(
        tmpDir: tmpDir,
        analysis: analysis,
        recorder: _FakeSpanRecorder(),
        transcribe:
            ({required model, required audioPath, required language}) async =>
                'Hä? Hä? Hä?',
      );
      await engine.start();
      final result = await engine.runOnce();
      await engine.stop();

      expect(result.classification.source, sourceUnreliableTranscript);
      expect(result.classification.trouble, isFalse);
      final event = (await analysis.store.events()).single;
      expect(event.gateReason, GateReason.transcriptUnreliable);
      expect(event.source, EventSource.detector);
      expect(event.difficulty, isFalse);
    });

    test('a classified cycle persists no gate reason', () async {
      final engine = _buildEngine(
        tmpDir: tmpDir,
        analysis: analysis,
        recorder: _FakeSpanRecorder(),
      );
      await engine.start();
      final result = await engine.runOnce();
      await engine.stop();

      expect(result.classification.source,
          isNot(anyOf(sourceSpeechGated, sourceUnreliableTranscript)));
      expect((await analysis.store.events()).single.gateReason, isNull);
    });
  });

  // A cycle carries its measured level and
  // nothing else about its surroundings.
  group('DetectionEngine stamps the measured level', () {
    late AnalysisService analysis;

    setUp(() async {
      analysis = await _buildAnalysisService(tmpDir);
    });

    tearDown(() async {
      await analysis.dispose();
    });

    test('every analysed cycle persists its rms level', () async {
      final engine = _buildEngine(
        tmpDir: tmpDir,
        analysis: analysis,
        recorder: _FakeSpanRecorder(),
      );
      await engine.start();
      final first = await engine.runOnce();
      final second = await engine.runOnce();
      await engine.stop();

      final events = await analysis.store.events();
      expect(events[0].rmsDbfs, first.analysis!.analysis.rmsDbfs);
      expect(events[1].rmsDbfs, second.analysis!.analysis.rmsDbfs);
    });
  });

  // The capture-stop fine-tune hook. The trainer is injected via the engine's
  // `trainDifficulty` seam so these tests observe the call and force a failure
  // without running real SGD — mirrors the retention-failure conventions above.
  group('DetectionEngine capture-stop difficulty fine-tune', () {
    Future<AnalysisService> analysisWithModelStore() async {
      final store = AnalysisStore(
        backend: _FfiAnalysisBackend(),
        keyProvider: () async => 'finetune-test-key',
        path: '${tmpDir.path}/analysis.db',
      );
      await store.open();
      await store.addEvent(AnalysisEvent(
        tsMillis: 1000,
        difficulty: true,
        freqSummaryDb: List<double>.filled(8, 20.0),
      ));
      return AnalysisService(
        store: store,
        model: DifficultyModel.seeded(7),
        modelStore: DifficultyModelStore('${tmpDir.path}/difficulty_model.json'),
      );
    }

    test('stop() fires the trainer exactly once, through the analysis store '
        'and model store', () async {
      final analysis = await analysisWithModelStore();
      addTearDown(analysis.dispose);

      var calls = 0;
      AnalysisStore? sawStore;
      DifficultyModelStore? sawModelStore;
      final engine = _buildEngine(
        tmpDir: tmpDir,
        analysis: analysis,
        trainDifficulty: ({
          required store,
          required model,
          required modelStore,
        }) async {
          calls++;
          sawStore = store;
          sawModelStore = modelStore;
          return null;
        },
      );

      await engine.start();
      await engine.stop();

      expect(calls, 1);
      expect(identical(sawStore, analysis.store), isTrue);
      expect(identical(sawModelStore, analysis.modelStore), isTrue);
    });

    test('a throwing trainer leaves stop() successful (failure-isolated)',
        () async {
      final analysis = await analysisWithModelStore();
      addTearDown(analysis.dispose);

      final engine = _buildEngine(
        tmpDir: tmpDir,
        analysis: analysis,
        trainDifficulty: ({
          required store,
          required model,
          required modelStore,
        }) async =>
            throw StateError('fine-tune boom'),
      );

      await engine.start();
      await engine.stop(); // must not throw
      expect(engine.isRunning, isFalse);
    });

    test('no fine-tune when the analysis service carries no model store '
        '(detection-only path stays inert)', () async {
      // `_buildAnalysisService` wires no model store — the guard must skip the
      // trainer entirely rather than call it with a null store.
      final analysis = await _buildAnalysisService(tmpDir);
      addTearDown(analysis.dispose);

      var calls = 0;
      final engine = _buildEngine(
        tmpDir: tmpDir,
        analysis: analysis,
        trainDifficulty: ({
          required store,
          required model,
          required modelStore,
        }) async {
          calls++;
          return null;
        },
      );

      await engine.start();
      await engine.stop();
      expect(calls, 0);
    });
  });

  // stop() must not hang when a teardown step queues behind a transcription
  // that holds the shared STT chain.
  group('DetectionEngine bounded teardown', () {
    test(
        'stop() completes and reports not-running when the inbox sweep is '
        'queued behind a chain item that never finishes', () async {
      final chain = SttSerialChain();
      final engine = _buildEngine(
        tmpDir: tmpDir,
        sttChain: chain,
        teardownStepTimeout: const Duration(milliseconds: 100),
      );
      await engine.start();
      expect(engine.isRunning, isTrue);

      // Jam the shared chain the way a long review transcription does: an
      // item that holds the tail so everything queued after it waits.
      unawaited(chain.run(() => Completer<void>().future));

      await engine.stop().timeout(const Duration(seconds: 5));
      expect(engine.isRunning, isFalse);
    });

    test(
        'stop() completes and reports not-running when the foreground '
        'service stop never returns', () async {
      final engine = _buildEngine(
        tmpDir: tmpDir,
        captureApi: _HangingStopCaptureApi(),
        teardownStepTimeout: const Duration(milliseconds: 100),
      );
      await engine.start();
      expect(engine.isRunning, isTrue);

      await engine.stop().timeout(const Duration(seconds: 5));
      expect(engine.isRunning, isFalse);
    });

    test('a hung teardown step is not surfaced as a stop() error', () async {
      final engine = _buildEngine(
        tmpDir: tmpDir,
        captureApi: _HangingStopCaptureApi(),
        teardownStepTimeout: const Duration(milliseconds: 100),
      );
      await engine.start();

      // Must complete normally: an abandoned wait is not a teardown failure
      // (the step may still finish later), so nothing propagates.
      await expectLater(
          engine.stop().timeout(const Duration(seconds: 5)), completes);
    });
  });

  // The periodic driver calls `runOnce()` without manual intervention.
  // These tests drive the timer with short intervals and bounded awaits.
  group('DetectionEngine periodic auto-cycle driver', () {
    test(
        'with cycleInterval set, multiple cycles run automatically while '
        'started', () async {
      var transcribeCalls = 0;
      final engine = _buildEngine(
        tmpDir: tmpDir,
        cycleInterval: const Duration(milliseconds: 50),
        transcribe:
            ({required model, required audioPath, required language}) async {
          transcribeCalls++;
          return 'Hä? Was?';
        },
      );
      await engine.start();
      await Future.delayed(const Duration(milliseconds: 220));
      await engine.stop();

      expect(transcribeCalls, greaterThanOrEqualTo(2));
    });

    test(
        'reentrancy guard: a slow cycle in flight starts no second cycle, and '
        'the missed ticks are caught up once it completes', () async {
      var transcribeCalls = 0;
      final gate = Completer<void>();
      var firstCallStarted = false;
      final engine = _buildEngine(
        tmpDir: tmpDir,
        cycleInterval: const Duration(milliseconds: 30),
        transcribe:
            ({required model, required audioPath, required language}) async {
          transcribeCalls++;
          if (!firstCallStarted) {
            firstCallStarted = true;
            await gate.future;
          }
          return 'Hä? Was?';
        },
      );
      await engine.start();

      // Several tick intervals elapse while the first cycle is parked on
      // `gate` — the reentrancy guard must keep every one of them from
      // starting a second cycle.
      await Future.delayed(const Duration(milliseconds: 150));
      expect(transcribeCalls, 1);

      gate.complete();
      // Let the parked cycle finish, the guard release, and (at least)
      // one more tick land.
      await Future.delayed(const Duration(milliseconds: 100));
      await engine.stop();

      expect(transcribeCalls, greaterThanOrEqualTo(2));
    });

    test('stop() cancels the timer: no further cycles after stop even past '
        'the interval', () async {
      var transcribeCalls = 0;
      final engine = _buildEngine(
        tmpDir: tmpDir,
        cycleInterval: const Duration(milliseconds: 30),
        transcribe:
            ({required model, required audioPath, required language}) async {
          transcribeCalls++;
          return 'Hä? Was?';
        },
      );
      await engine.start();
      await Future.delayed(const Duration(milliseconds: 80));
      await engine.stop();

      // stop() awaits the cycle in flight at that instant, so the count is final the moment
      // it returns: no quiesce needed before snapshotting it.
      final countAtStop = transcribeCalls;
      expect(countAtStop, greaterThanOrEqualTo(1));

      // Real delay spanning several further tick intervals: no growth is
      // allowed past the post-quiesce snapshot, since the timer is gone.
      await Future.delayed(const Duration(milliseconds: 150));
      expect(transcribeCalls, countAtStop);
    });

    test(
        'default-null cycleInterval: starting the raw engine runs no '
        'automatic cycles', () async {
      var transcribeCalls = 0;
      final engine = _buildEngine(
        tmpDir: tmpDir,
        transcribe:
            ({required model, required audioPath, required language}) async {
          transcribeCalls++;
          return 'Hä? Was?';
        },
      );
      expect(engine.cycleInterval, isNull);

      await engine.start();
      await Future.delayed(const Duration(milliseconds: 150));
      await engine.stop();

      expect(transcribeCalls, 0);
    });

    test(
        'DetectionEngine.production derives cycleInterval from '
        'settings.cycleIntervalSeconds (default 30s)', () {
      final engine = DetectionEngine.production();
      expect(engine.cycleInterval, const Duration(seconds: 30));
    });

    test(
        'DetectionEngine.production derives cycleInterval from a custom '
        'settings.cycleIntervalSeconds', () {
      final engine = DetectionEngine.production(
        settings: const AppSettings(
          nuiPersistenceEnabled: true,
          cycleIntervalSeconds: 120,
        ),
      );
      expect(engine.cycleInterval, const Duration(seconds: 120));
    });

    test(
        'DetectionEngine.production: an explicit cycleInterval param '
        'overrides settings', () {
      final engine = DetectionEngine.production(
        settings: const AppSettings(
          nuiPersistenceEnabled: true,
          cycleIntervalSeconds: 120,
        ),
        cycleInterval: const Duration(seconds: 90),
      );
      expect(engine.cycleInterval, const Duration(seconds: 90));
    });
  });

  // The flag-review session freezes an immutable RAM snapshot, slices the
  // bundle at the marked position, and suspends automatic cycles while open.
  group('DetectionEngine flag-review session', () {
    test('beginFlagReview returns null when the engine is not running',
        () async {
      final engine = _buildEngine(tmpDir: tmpDir, recorder: _bufferRecorder());
      expect(engine.beginFlagReview(), isNull);
    });

    test('beginFlagReview returns null when the recorder cannot span-read',
        () async {
      // Default _NoopRecorder does not implement SpanReadableSource.
      final engine = _buildEngine(tmpDir: tmpDir);
      await engine.start();
      expect(engine.beginFlagReview(), isNull);
      await engine.stop();
    });

    test(
        'a second beginFlagReview throws while one is open, and works again '
        'after the first closes', () async {
      final engine = _buildEngine(tmpDir: tmpDir, recorder: _bufferRecorder());
      await engine.start();
      final session = engine.beginFlagReview();
      expect(session, isNotNull);
      expect(() => engine.beginFlagReview(), throwsA(isA<StateError>()));
      await session!.close();
      final second = engine.beginFlagReview();
      expect(second, isNotNull);
      await second!.close();
      await engine.stop();
    });

    test(
        'the frozen snapshot is immutable to buffer writes made after begin',
        () async {
      final recorder = _bufferRecorder(fillSeconds: 40);
      final engine = _buildEngine(
        tmpDir: tmpDir,
        recorder: recorder,
        settings: const AppSettings(
            nuiPersistenceEnabled: true,
            rollingWindowSeconds: 60, retrospectWindowSeconds: 10),
      );
      await engine.start();
      final session = engine.beginFlagReview()!;
      expect(session.snapshotLength, const Duration(seconds: 40));

      final frozenSamples = List<int>.of(session.snapshotSamples);
      final previewBefore =
          session.previewAt(session.snapshotLength).samples;

      // The live buffer keeps rolling on: push 5 more seconds of a distinct
      // value. The frozen snapshot must not observe any of it.
      recorder.buffer.push(List<int>.filled(1000 * 5, 32000));

      expect(session.snapshotSamples, frozenSamples);
      expect(session.previewAt(session.snapshotLength).samples, previewBefore);

      await session.close();
      await engine.stop();
    });

    test(
        'previewAt at a mid-snapshot position covers the full retrospect '
        'window, unclamped', () async {
      final engine = _buildEngine(
        tmpDir: tmpDir,
        recorder: _bufferRecorder(fillSeconds: 40),
        settings: const AppSettings(
            nuiPersistenceEnabled: true,
            rollingWindowSeconds: 60, retrospectWindowSeconds: 10),
      );
      await engine.start();
      final session = engine.beginFlagReview()!;

      final preview = session.previewAt(const Duration(seconds: 30));
      expect(preview.clamped, isFalse);
      expect(preview.requestedLength, const Duration(seconds: 10));
      expect(preview.coveredLength, const Duration(seconds: 10));
      expect(preview.coveredOffset, const Duration(seconds: 10)); // 40 − 30
      expect(preview.samples, hasLength(10 * 1000));

      await session.close();
      await engine.stop();
    });

    test(
        'previewAt closer to the start than the retrospect window clamps the '
        'covered length', () async {
      final engine = _buildEngine(
        tmpDir: tmpDir,
        recorder: _bufferRecorder(fillSeconds: 40),
        settings: const AppSettings(
            nuiPersistenceEnabled: true,
            rollingWindowSeconds: 60, retrospectWindowSeconds: 10),
      );
      await engine.start();
      final session = engine.beginFlagReview()!;

      final preview = session.previewAt(const Duration(seconds: 4));
      expect(preview.clamped, isTrue);
      expect(preview.requestedLength, const Duration(seconds: 10));
      expect(preview.coveredLength, const Duration(seconds: 4));
      expect(preview.samples, hasLength(4 * 1000));

      await session.close();
      await engine.stop();
    });

    test('previewAt validates the position is within the snapshot', () async {
      final engine = _buildEngine(
        tmpDir: tmpDir,
        recorder: _bufferRecorder(fillSeconds: 40),
        settings: const AppSettings(
            nuiPersistenceEnabled: true,
            rollingWindowSeconds: 60, retrospectWindowSeconds: 10),
      );
      await engine.start();
      final session = engine.beginFlagReview()!;

      expect(() => session.previewAt(const Duration(seconds: -1)),
          throwsArgumentError);
      expect(() => session.previewAt(const Duration(seconds: 41)),
          throwsArgumentError);
      // Both boundaries are valid.
      expect(session.previewAt(Duration.zero).coveredLength, Duration.zero);
      expect(session.previewAt(const Duration(seconds: 40)).coveredLength,
          const Duration(seconds: 10));

      await session.close();
      await engine.stop();
    });

    test(
        'confirmAt writes a manualflag bundle from the frozen snapshot slice '
        'with the right pointOfTime, persists the source:user event, runs '
        'retention, and closes the session', () async {
      final analysis = await _buildAnalysisService(tmpDir);
      addTearDown(analysis.dispose);
      final spyWriter = _SpyNuiWriter();
      final anchor = DateTime.utc(2100, 1, 3, 3, 0, 0);

      final engine = _buildEngine(
        tmpDir: tmpDir,
        recorder: _bufferRecorder(fillSeconds: 40),
        settings: const AppSettings(
            nuiPersistenceEnabled: true,
            rollingWindowSeconds: 60, retrospectWindowSeconds: 10),
        analysis: analysis,
        nuiWriter: spyWriter,
        now: () => anchor,
      );
      await engine.start();
      final session = engine.beginFlagReview()!;
      final ref = await session.confirmAt(const Duration(seconds: 30));
      await engine.stop();

      expect(ref, spyWriter.result.bundleName);
      expect(spyWriter.captureCalls, 1);
      expect(spyWriter.lastTrigger, NuiTrigger.manualflag);
      // The persisted audio is the 10 s snapshot slice (retrospect window),
      // sliced from the frozen copy — not a fresh live-buffer read.
      expect(spyWriter.lastSpan!.samples, hasLength(10 * 1000));
      expect(spyWriter.lastSpan!.coveredLength, const Duration(seconds: 10));
      // pointOfTime = anchor − (snapshotLength − position) = anchor − 10 s.
      expect(spyWriter.lastPointOfTime,
          anchor.subtract(const Duration(seconds: 10)));
      // A manual flag marks an instant, not a span: both bounds
      // are the confirmed position, which is the covered end of the audio.
      expect(spyWriter.lastMarkedStart,
          anchor.subtract(const Duration(seconds: 10)));
      expect(spyWriter.lastMarkedEnd, spyWriter.lastMarkedStart);
      // Retention pass ran off the successful capture.
      expect(spyWriter.enforceRetentionCalls, 1);

      final events = await analysis.store.events();
      expect(events, hasLength(1));
      expect(events.single.source, EventSource.user);
      expect(events.single.difficulty, true);
      expect(events.single.nuiRef, spyWriter.result.bundleName);

      expect(session.isClosed, isTrue);
    });

    test(
        'confirmAt with persistence disabled persists the source:user event '
        'only — no writer call, no retention, session closed', () async {
      final analysis = await _buildAnalysisService(tmpDir);
      addTearDown(analysis.dispose);
      final spyWriter = _SpyNuiWriter();

      final engine = _buildEngine(
        tmpDir: tmpDir,
        recorder: _bufferRecorder(fillSeconds: 40),
        settings: const AppSettings(
          rollingWindowSeconds: 60,
          retrospectWindowSeconds: 10,
          nuiPersistenceEnabled: false,
        ),
        analysis: analysis,
        nuiWriter: spyWriter,
      );
      await engine.start();
      final session = engine.beginFlagReview()!;
      final ref = await session.confirmAt(const Duration(seconds: 20));
      await engine.stop();

      expect(ref, isNull);
      expect(spyWriter.captureCalls, 0);
      expect(spyWriter.enforceRetentionCalls, 0);

      final events = await analysis.store.events();
      expect(events, hasLength(1));
      expect(events.single.source, EventSource.user);
      expect(events.single.difficulty, true);
      expect(events.single.nuiRef, isNull);

      expect(session.isClosed, isTrue);
    });

    test('previewAt/confirmAt/snapshotSamples on a closed session throw',
        () async {
      final engine = _buildEngine(
        tmpDir: tmpDir,
        recorder: _bufferRecorder(fillSeconds: 40),
        settings: const AppSettings(
            nuiPersistenceEnabled: true,
            rollingWindowSeconds: 60, retrospectWindowSeconds: 10),
      );
      await engine.start();
      final session = engine.beginFlagReview()!;
      await session.close();

      expect(() => session.snapshotSamples, throwsA(isA<StateError>()));
      expect(() => session.previewAt(const Duration(seconds: 10)),
          throwsA(isA<StateError>()));
      expect(() => session.confirmAt(const Duration(seconds: 10)),
          throwsA(isA<StateError>()));

      await engine.stop();
    });

    test(
        'an open flag review suspends automatic cycles; closing it resumes '
        'them', () async {
      var transcribeCalls = 0;
      final engine = _buildEngine(
        tmpDir: tmpDir,
        recorder: _bufferRecorder(fillSeconds: 5),
        cycleInterval: const Duration(milliseconds: 50),
        transcribe:
            ({required model, required audioPath, required language}) async {
          transcribeCalls++;
          return 'Hä? Was?';
        },
      );
      await engine.start();

      // Cycles accumulate while running with no review open.
      await Future.delayed(const Duration(milliseconds: 130));
      expect(transcribeCalls, greaterThanOrEqualTo(1));

      final session = engine.beginFlagReview()!;
      // beginFlagReview() suspends new cycles immediately but (by design)
      // doesn't await one already in flight — quiesce past that legitimate
      // completion before freezing the count, rather than racing it with a
      // flat delay.
      final atSuspend = await _quiesceCount(() => transcribeCalls);
      // Across several further 50 ms tick intervals the count must not move.
      await Future.delayed(const Duration(milliseconds: 200));
      expect(transcribeCalls, atSuspend);

      await session.close();
      // Cycles resume once the review closes.
      await Future.delayed(const Duration(milliseconds: 200));
      expect(transcribeCalls, greaterThan(atSuspend));

      await engine.stop();
    });

    test('stop() during an open flag review force-closes it without error',
        () async {
      final engine = _buildEngine(
        tmpDir: tmpDir,
        recorder: _bufferRecorder(fillSeconds: 5),
        cycleInterval: const Duration(milliseconds: 50),
        transcribe:
            ({required model, required audioPath, required language}) async =>
                'Hä? Was?',
      );
      await engine.start();
      final session = engine.beginFlagReview()!;
      expect(session.isClosed, isFalse);

      await engine.stop();
      expect(session.isClosed, isTrue);
      // Not running now → a fresh beginFlagReview is refused (null).
      expect(engine.beginFlagReview(), isNull);
    });
  });

  group('NUI decision recorded', () {
    // Every bundle records which source produced its verdict.
    Future<_SpyNuiWriter> runCycle({
      required String llmReply,
      required String transcript,
    }) async {
      final tmp = await Directory.systemTemp.createTemp('decision_test');
      final writer = _SpyNuiWriter();
      final recorder = _FakeSpanRecorder()
        ..nextSpan = _spanRead(
          requestedLength: const Duration(seconds: 30),
          coveredLength: const Duration(seconds: 30),
        );
      final analysis = await _buildAnalysisService(tmp);
      final engine = _buildEngine(
        tmpDir: tmp,
        analysis: analysis,
        recorder: recorder,
        nuiWriter: writer,
        llmReply: llmReply,
        settings: const AppSettings(nuiPersistenceEnabled: true),
        transcribe: ({required model, required audioPath, required language}) async =>
            transcript,
      );
      await engine.start();
      await engine.runOnce();
      await engine.stop();
      await engine.dispose();
      await analysis.dispose();
      return writer;
    }

    test('an auto-trigger records source, latency and verified evidence',
        () async {
      final writer = await runCycle(
        llmReply: 'TROUBLE: "Was hast du gesagt"',
        transcript: 'Hallo. Was hast du gesagt? Ich verstehe nicht.',
      );
      expect(writer.lastDecision, isNotNull);
      expect(writer.lastDecision!.source, sourceLlm);
      expect(writer.lastDecision!.evidence, 'Was hast du gesagt');
    });

    test('an auto-trigger hands the writer a severity from its cues',
        () async {
      final one = await runCycle(
        llmReply: 'TROUBLE: "Was hast du gesagt"',
        transcript: 'Hallo. Was hast du gesagt? Ich verstehe nicht.',
      );
      expect(one.lastSeverity, nuiSeverityOf(1, one.lastRmsDbfs));
      final three = await runCycle(
        llmReply: 'TROUBLE: "Wie bitte"',
        transcript: 'Hä? Wie bitte? Was hast du gesagt?',
      );
      expect(three.lastSeverity, NuiSeverity.high);
    });

    test('an unsupported TROUBLE writes no bundle at all', () async {
      // Quote absent from the transcript -> downgraded -> not difficult ->
      // no NUI. This is the whole point of the change.
      final writer = await runCycle(
        llmReply: 'TROUBLE: "kannst du das bitte wiederholen"',
        transcript: 'Hallo. Das Wetter ist heute schoen.',
      );
      expect(writer.lastDecision, isNull,
          reason: 'a hallucinated quote must not produce an NUI');
    });
  });

  // ------------------------------------------------------------------
  // ------------------------------------------------------------------
  group('DetectionEngine battery warning', () {
    test('a cycle at 9 percent unplugged keeps capturing and publishes the '
        'reading', () async {
      final engine = _buildEngine(
        tmpDir: tmpDir,
        cycleInterval: const Duration(milliseconds: 30),
        battery: FakeBatteryReader.fixed(
            const BatteryStatus(levelPercent: 9, isCharging: false)),
      );
      await engine.start();
      await _waitUntil(() => engine.status.value.batteryLevel != null);

      expect(engine.isRunning, isTrue,
          reason: 'the battery never ends a session');
      expect(engine.status.value.running, isTrue);
      expect(engine.status.value.batteryLevel, 9);
      expect(engine.status.value.charging, isFalse);
      expect(engine.status.value.stopReason, isNull);

      // Capture keeps running at a low battery level.
      await Future.delayed(const Duration(milliseconds: 150));
      expect(engine.isRunning, isTrue);
      await engine.stop();
      expect(engine.status.value.stopReason, EngineStopReason.operator);
    });

    test('the same level while charging publishes charging true', () async {
      final engine = _buildEngine(
        tmpDir: tmpDir,
        cycleInterval: const Duration(milliseconds: 30),
        battery: FakeBatteryReader.fixed(
            const BatteryStatus(levelPercent: 9, isCharging: true)),
      );
      await engine.start();
      await _waitUntil(() => engine.status.value.batteryLevel != null);

      expect(engine.isRunning, isTrue);
      expect(engine.status.value.batteryLevel, 9);
      expect(engine.status.value.charging, isTrue);
      await engine.stop();
    });

    test('a reader with no reading publishes no level, and a reading that '
        'disappears is cleared again', () async {
      final reader = FakeBatteryReader.scripted(const [
        BatteryStatus(levelPercent: 9, isCharging: false),
        null,
      ]);
      final engine = _buildEngine(
        tmpDir: tmpDir,
        cycleInterval: const Duration(milliseconds: 30),
        battery: reader,
      );
      await engine.start();
      await _waitUntil(() => engine.status.value.batteryLevel == 9);
      // The second cycle has nothing to report. The level must go back to
      // null rather than stay on the last number the platform happened to
      // give, which is what a `??`-style merge would leave behind.
      await _waitUntil(
          () => reader.reads > 1 && engine.status.value.batteryLevel == null);

      expect(engine.isRunning, isTrue, reason: 'no reading is not a reason to '
          'stop capturing');
      expect(engine.status.value.batteryLevel, isNull);
      expect(engine.status.value.charging, isNull);
      await engine.stop();
    });

    test('a session with no reader wired takes no reading and reports none',
        () async {
      final engine = _buildEngine(
        tmpDir: tmpDir,
        cycleInterval: const Duration(milliseconds: 30),
      );
      await engine.start();
      await Future.delayed(const Duration(milliseconds: 150));

      expect(engine.isRunning, isTrue);
      expect(engine.status.value.batteryLevel, isNull);
      expect(engine.status.value.charging, isNull);
      await engine.stop();
    });

    test('start() at 1 percent and not charging starts', () async {
      final reader = FakeBatteryReader.fixed(
          const BatteryStatus(levelPercent: 1, isCharging: false));
      final engine = _buildEngine(tmpDir: tmpDir, battery: reader);

      expect(await engine.start(), isA<StartedOk>());
      expect(engine.isRunning, isTrue);
      expect(reader.reads, 0,
          reason: 'the level is read per cycle, never as a gate on start');
      await _waitUntil(() => engine.status.value.startStep == null);
      expect(engine.status.value, const EngineStatus(running: true));
      await engine.stop();
    });

    test('the warning threshold is a constant and a session ends for exactly '
        'three reasons', () {
      expect(DetectionEngine.lowBatteryWarningPercent, 10);
      expect(EngineStopReason.values,
          [
            EngineStopReason.operator,
            EngineStopReason.error,
            EngineStopReason.modelUnavailable,
          ],
          reason: 'no low-battery stop reason exists');
    });

    test('an operator stop records the operator reason', () async {
      final engine = _buildEngine(tmpDir: tmpDir);
      await engine.start();
      expect(engine.status.value.running, isTrue);
      expect(engine.status.value.stopReason, isNull);

      await engine.stop();
      expect(engine.status.value.running, isFalse);
      expect(engine.status.value.stopReason, EngineStopReason.operator);
      expect(engine.status.value.batteryLevel, isNull);
    });

    test('stop() is re-entrant: two overlapping calls tear down once',
        () async {
      final captureApi = _FakeCaptureApi();
      final engine = _buildEngine(tmpDir: tmpDir, captureApi: captureApi);
      await engine.start();
      await Future.wait([engine.stop(), engine.stop()]);
      expect(captureApi.stopCount, 1);
    });
  });

  // ------------------------------------------------------------------
  // ------------------------------------------------------------------
  group('DetectionEngine judged windows', () {
    /// A clock the test moves by hand, so a cycle's cost is a number rather
    /// than a race.
    late DateTime clock;
    late AnalysisService analysis;

    setUp(() async {
      clock = DateTime.utc(2026, 1, 15, 19, 0, 0);
      analysis = await _buildAnalysisService(tmpDir);
    });

    DetectionEngine engineWith(
      _LengthAwareRecorder recorder, {
      Duration transcribeCost = const Duration(seconds: 45),
      AnalysisService? analysisService,
      NuiWriter? nuiWriter,
      String llmReply = 'TROUBLE: "Hä?"',
    }) =>
        _buildEngine(
          tmpDir: tmpDir,
          recorder: recorder,
          analysis: analysisService,
          nuiWriter: nuiWriter,
          llmReply: llmReply,
          now: () => clock,
          transcribe:
              ({required model, required audioPath, required language}) async {
            // A cycle costs wall-clock time, which is the whole premise: a
            // speech-bearing cycle can outrun its 30 s interval.
            clock = clock.add(transcribeCost);
            return 'Hä? Was?';
          },
        );

    test('under a cycle slower than the interval, three windows are contiguous '
        'and none exceeds the bound', () async {
      final recorder = _LengthAwareRecorder(clock: () => clock);
      final engine = engineWith(recorder);
      await engine.start();
      for (var i = 0; i < 3; i++) {
        await engine.runOnce();
      }
      await engine.stop();

      // Three cycles plus the final one stop() runs over the 45 s the third
      // cycle's decode left unjudged. It is
      // held to the same bound and the same contiguity as every other.
      expect(recorder.windows, hasLength(4));
      for (final w in recorder.windows) {
        expect(w.end.difference(w.start), lessThanOrEqualTo(engine.maxJudgedWindow),
            reason: 'no window may exceed twice the chunk window');
      }
      for (var i = 1; i < recorder.windows.length; i++) {
        final gap = recorder.windows[i]
            .start
            .difference(recorder.windows[i - 1].end)
            .abs();
        expect(gap, lessThan(const Duration(milliseconds: 100)),
            reason: 'window $i must start where window ${i - 1} ended');
      }
    });

    test('with a fast cycle, windows stay one chunk window long', () async {
      final recorder = _LengthAwareRecorder(clock: () => clock);
      final engine = engineWith(
        recorder,
        // A gated-fast cycle: the clock still moves by one tick between
        // cycles, which is what the timer would do.
        transcribeCost: const Duration(seconds: 30),
      );
      await engine.start();
      for (var i = 0; i < 3; i++) {
        await engine.runOnce();
      }
      await engine.stop();

      // The first cycle of a session judges the bound; the
      // buffer clamps it in production. Every cycle after it is one chunk
      // window.
      expect(recorder.windows.first.end.difference(recorder.windows.first.start),
          engine.maxJudgedWindow);
      for (final w in recorder.windows.skip(1)) {
        expect(w.end.difference(w.start), const Duration(seconds: 30));
      }
    });

    test('a gap longer than the bound judges the bound and counts the rest',
        () async {
      final recorder = _LengthAwareRecorder(
        clock: () => clock,
        // A real buffer holds max(rolling, retrospect) = 180 s at defaults,
        // so the bound is never the buffer here: it is the bound.
        holds: const Duration(seconds: 180),
        sampleRateHz: 200,
      );
      final engine = engineWith(recorder, transcribeCost: Duration.zero);
      await engine.start();
      await engine.runOnce();
      expect(engine.status.value.coverageGapTotal, Duration.zero);

      // Cycles suspended far longer than the bound: a flag review the
      // operator left open, or a stall.
      clock = clock.add(const Duration(seconds: 300));
      await engine.runOnce();
      await engine.stop();

      final last = recorder.windows.last;
      expect(last.end.difference(last.start), engine.maxJudgedWindow,
          reason: 'the cycle judges the bound, not the whole gap');
      expect(engine.status.value.coverageGapTotal,
          const Duration(seconds: 300) - engine.maxJudgedWindow);
    });

    test('a tick missed under load is caught up as soon as the cycle ends',
        () async {
      var transcribeCalls = 0;
      final gate = Completer<void>();
      final engine = _buildEngine(
        tmpDir: tmpDir,
        cycleInterval: const Duration(milliseconds: 30),
        transcribe:
            ({required model, required audioPath, required language}) async {
          transcribeCalls++;
          if (transcribeCalls == 1) await gate.future;
          return 'Hä? Was?';
        },
      );
      await engine.start();
      await _waitUntil(() => engine.status.value.startStep == null);
      // Several ticks land while the first cycle is parked: none of them may
      // start a concurrent cycle.
      await Future.delayed(const Duration(milliseconds: 150));
      expect(transcribeCalls, 1);

      gate.complete();
      // The catch-up cycle runs on the FIRST one finishing, well inside one
      // further tick interval, so this cannot be the timer's doing.
      await _waitUntil(() => transcribeCalls >= 2,
          timeout: const Duration(milliseconds: 25));
      expect(transcribeCalls, greaterThanOrEqualTo(2));
      await engine.stop();
    });

    test('a long window\'s marked window and transcript line span the window',
        () async {
      final recorder = _LengthAwareRecorder(clock: () => clock)
        ..nextSpan = _spanRead(
          requestedOffset: Duration.zero,
          requestedLength: const Duration(seconds: 120),
          coveredOffset: Duration.zero,
          coveredLength: const Duration(seconds: 120),
        );
      final spyWriter = _SpyNuiWriter();
      final engine = engineWith(
        recorder,
        transcribeCost: Duration.zero,
        analysisService: analysis,
        nuiWriter: spyWriter,
      );
      await engine.start();
      // The first cycle of a session judges the bound: 60 s at defaults.
      await engine.runOnce();
      await engine.stop();

      final window = recorder.windows.single;
      expect(window.end.difference(window.start), engine.maxJudgedWindow);
      expect(spyWriter.captureCalls, 1);
      expect(spyWriter.lastMarkedEnd, window.end);
      expect(spyWriter.lastMarkedStart, window.start,
          reason: 'the marker is derived from the window, not from a fixed '
              'chunk length');
      final lines = spyWriter.lastTranscriptLines!;
      expect(lines, hasLength(1));
      expect(lines.single.start, window.start);
      expect(lines.single.end, window.end);
    });
  });

  // ------------------------------------------------------------------
  // ------------------------------------------------------------------
  // The old stop() released the classifier and swept the inbox while a cycle
  // was mid-decode, so the cycle died with "classifyRaw before warmUp / after
  // release" and persisted nothing, and the audio since the last judged
  // window was never judged at all.
  group('DetectionEngine finishes its cycles at stop', () {
    late DateTime clock;
    late AnalysisService analysis;

    setUp(() async {
      clock = DateTime.utc(2026, 1, 15, 12, 0, 0);
      analysis = await _buildAnalysisService(tmpDir);
    });

    tearDown(() async {
      await analysis.dispose();
    });

    test('a cycle parked in transcription at stop still persists its event '
        'and records its session cycle, before the classifier and the inbox '
        'are released', () async {
      final events = <String>[];
      final gate = Completer<void>();
      var transcribeCalls = 0;
      final spy = _SpySessionRecorder(tmpDir);
      final engine = _buildEngine(
        tmpDir: tmpDir,
        recorder: _LengthAwareRecorder(clock: () => clock, events: events),
        captureApi: _LoggingCaptureApi(events),
        analysis: analysis,
        now: () => clock,
        eventLog: events,
        cycleInterval: const Duration(milliseconds: 30),
        sessionRecorder: spy,
        testSessionRecordingEnabled: true,
        transcribe:
            ({required model, required audioPath, required language}) async {
          final n = ++transcribeCalls;
          events.add('transcribe $n start');
          if (n == 1) await gate.future;
          events.add('transcribe $n end');
          return 'Hä? Was?';
        },
      );
      await engine.start();
      await _waitUntil(() => transcribeCalls == 1);
      expect(transcribeCalls, 1);

      final stopping = engine.stop();
      await _waitUntil(() => events.contains('service stop'));
      // The mic and the service are already released; the thinking is not.
      expect(events, containsAll(<String>['recorder stop', 'service stop']));
      expect(events, isNot(contains('classifier release')));
      expect(engine.isRunning, isTrue);

      gate.complete();
      await stopping;
      await _waitUntil(() => spy.cycles.isNotEmpty);

      expect(engine.isRunning, isFalse);
      expect(await analysis.store.events(), hasLength(1));
      expect(spy.cycles, hasLength(1));
      expect(transcribeCalls, 1,
          reason: 'the clock never moved, so there is no remainder to judge');
      final cycleEnd = events.indexOf('transcribe 1 end');
      final release = events.indexOf('classifier release');
      expect(release, greaterThan(cycleEnd));
      expect(events.lastIndexOf('inbox sweep'), greaterThan(release));
    });

    test('a stop 25 s after the last judged window judges those seconds as '
        'one final cycle', () async {
      final spy = _SpySessionRecorder(tmpDir);
      final recorder = _LengthAwareRecorder(clock: () => clock);
      final engine = _buildEngine(
        tmpDir: tmpDir,
        recorder: recorder,
        analysis: analysis,
        now: () => clock,
        sessionRecorder: spy,
        testSessionRecordingEnabled: true,
      );
      await engine.start();
      await engine.runOnce();
      clock = clock.add(const Duration(seconds: 25));
      final stopAt = clock;
      await engine.stop();
      await _waitUntil(() => spy.cycles.length >= 2);

      expect(recorder.windows, hasLength(2));
      final tail = recorder.windows.last;
      expect(tail.end, stopAt);
      expect(tail.end.difference(tail.start), const Duration(seconds: 30),
          reason: 'extended to the chunk window, as every cycle is');
      expect(await analysis.store.events(), hasLength(2));
      expect(spy.cycles, hasLength(2));
      expect(engine.isRunning, isFalse);
      expect(engine.status.value.running, isFalse);
    });

    test('a remainder under minSpeechForClassify runs no final cycle',
        () async {
      final recorder = _LengthAwareRecorder(clock: () => clock);
      final engine = _buildEngine(
        tmpDir: tmpDir,
        recorder: recorder,
        analysis: analysis,
        now: () => clock,
      );
      await engine.start();
      await engine.runOnce();
      clock = clock.add(DetectionEngine.minSpeechForClassify -
          const Duration(milliseconds: 1));
      await engine.stop();

      expect(recorder.windows, hasLength(1));
      expect(await analysis.store.events(), hasLength(1));
    });

    // A recorded test session's last cycle is
    // transcribed even under the speech gate, and never classified.
    for (final recording in [true, false]) {
      test('a gated final cycle is transcribed only while test sessions '
          'are recorded (recording: $recording)', () async {
        final spy = _SpySessionRecorder(tmpDir);
        var transcribeCalls = 0;
        final engine = _buildEngine(
          tmpDir: tmpDir,
          recorder: _LengthAwareRecorder(clock: () => clock),
          analysis: analysis,
          now: () => clock,
          sessionRecorder: spy,
          testSessionRecordingEnabled: recording,
          speechDetector: FakeSpeechRegionDetector(const <SpeechRegion>[]),
          llmReply: 'TROUBLE: "Hä?"',
          transcribe:
              ({required model, required audioPath, required language}) async {
            transcribeCalls++;
            return 'Hä? Was?';
          },
        );
        await engine.start();
        await engine.runOnce();
        expect(transcribeCalls, 0, reason: 'a gated live cycle stays gated');
        clock = clock.add(const Duration(seconds: 25));
        await engine.stop();

        expect(transcribeCalls, recording ? 1 : 0);
        final events = await analysis.store.events();
        expect(events, hasLength(2));
        expect(events.every((e) => !e.difficulty), isTrue,
            reason: 'the gate still protects the classifier');
        expect(events.last.gateReason, GateReason.speechGated);
        if (recording) {
          await _waitUntil(() => spy.cycles.length >= 2);
          expect(spy.cycles.last.outcome, SessionRecorder.outcomeSpeechGated);
          expect(spy.cycles.last.transcript, 'Hä? Was?');
        }
      });
    }

    test('a gated final cycle drops a transcript the reliability gate '
        'rejects and stays speech_gated', () async {
      final spy = _SpySessionRecorder(tmpDir);
      final engine = _buildEngine(
        tmpDir: tmpDir,
        recorder: _LengthAwareRecorder(clock: () => clock),
        analysis: analysis,
        now: () => clock,
        sessionRecorder: spy,
        testSessionRecordingEnabled: true,
        speechDetector: FakeSpeechRegionDetector(const <SpeechRegion>[]),
        transcribe:
            ({required model, required audioPath, required language}) async =>
                'eins zwei drei vier fuenf sechs sieben. ' * 6,
      );
      await engine.start();
      await engine.runOnce();
      clock = clock.add(const Duration(seconds: 25));
      await engine.stop();

      await _waitUntil(() => spy.cycles.length >= 2);
      expect(spy.cycles.last.outcome, SessionRecorder.outcomeSpeechGated);
      expect(spy.cycles.last.transcript, isEmpty);
      final events = await analysis.store.events();
      expect(events.last.gateReason, GateReason.speechGated);
    });

    test('every judged cycle is on disk when stop returns', () async {
      final recorder = SessionRecorder(
        supportDirResolver: () async => tmpDir,
        encoder: _SlowEncoder(),
      );
      final engine = _buildEngine(
        tmpDir: tmpDir,
        recorder: _LengthAwareRecorder(clock: () => clock),
        analysis: analysis,
        now: () => clock,
        sessionRecorder: recorder,
        testSessionRecordingEnabled: true,
        transcribe:
            ({required model, required audioPath, required language}) async =>
                '[Musik]',
      );
      await engine.start();
      await _waitUntil(() => engine.status.value.startStep == null);
      clock = clock.add(const Duration(seconds: 25));
      await engine.stop();

      final index = await recorder.indexCycles();
      expect(index.byStamp, hasLength(1));
      expect(index.byStamp.values.single.outcome,
          SessionRecorder.outcomeTranscriptUnreliable);
    });

    test('a recorded test session judges a remainder from one second',
        () async {
      final recorder = _LengthAwareRecorder(clock: () => clock);
      final engine = _buildEngine(
        tmpDir: tmpDir,
        recorder: recorder,
        analysis: analysis,
        now: () => clock,
        sessionRecorder: _SpySessionRecorder(tmpDir),
        testSessionRecordingEnabled: true,
      );
      await engine.start();
      await engine.runOnce();
      clock = clock.add(const Duration(milliseconds: 1500));
      await engine.stop();

      expect(recorder.windows, hasLength(2));
    });

    test('the recorder and the capture service are stopped before the final '
        "cycle's transcription starts", () async {
      final captureApi = _FakeCaptureApi();
      final recorder = _LengthAwareRecorder(clock: () => clock);
      final seen = <({bool recording, int serviceStops})>[];
      final engine = _buildEngine(
        tmpDir: tmpDir,
        recorder: recorder,
        captureApi: captureApi,
        now: () => clock,
        transcribe:
            ({required model, required audioPath, required language}) async {
          seen.add((
            recording: recorder.isRecording,
            serviceStops: captureApi.stopCount,
          ));
          return 'Hä? Was?';
        },
      );
      await engine.start();
      await engine.runOnce();
      clock = clock.add(const Duration(seconds: 25));
      await engine.stop();

      expect(seen, hasLength(2));
      expect(seen.first.recording, isTrue);
      expect(seen.last.recording, isFalse);
      expect(seen.last.serviceStops, 1);
    });

    test('an operator stop on a dead mic runs no final cycle', () async {
      final recorder = _LengthAwareRecorder(clock: () => clock);
      var transcribeCalls = 0;
      final engine = _buildEngine(
        tmpDir: tmpDir,
        recorder: recorder,
        now: () => clock,
        transcribe:
            ({required model, required audioPath, required language}) async {
          transcribeCalls++;
          return 'Hä? Was?';
        },
      );
      await engine.start();
      await engine.runOnce();
      clock = clock.add(const Duration(seconds: 25));
      recorder.killStream();
      await engine.stop();

      expect(recorder.windows, hasLength(1));
      expect(transcribeCalls, 1);
      expect(engine.isRunning, isFalse);
    });

    test('a cycle that ends capture on mic loss runs no final cycle and does '
        'not wait on itself', () async {
      final recorder = _LengthAwareRecorder(clock: () => clock)
        ..restartThrows = true;
      var transcribeCalls = 0;
      final engine = _buildEngine(
        tmpDir: tmpDir,
        recorder: recorder,
        now: () => clock,
        transcribe:
            ({required model, required audioPath, required language}) async {
          transcribeCalls++;
          return 'Hä? Was?';
        },
      );
      await engine.start();
      await engine.runOnce();
      clock = clock.add(const Duration(seconds: 25));
      recorder.killStream();

      // Well under the 2 s final-phase ceiling: a stop that waited on the
      // very cycle that called it would only return at that ceiling.
      await expectLater(
        engine.runOnce().timeout(const Duration(seconds: 1)),
        throwsA(isA<StateError>()),
      );
      expect(recorder.windows, hasLength(1));
      expect(transcribeCalls, 1);
      expect(engine.isRunning, isFalse);
    });

    test('a stop during an open flag review runs no final cycle', () async {
      final recorder = _LengthAwareRecorder(clock: () => clock)
        ..nextSpan = _spanRead(
          requestedLength: const Duration(seconds: 60),
          coveredLength: const Duration(seconds: 60),
        );
      final engine = _buildEngine(
        tmpDir: tmpDir,
        recorder: recorder,
        now: () => clock,
      );
      await engine.start();
      await engine.runOnce();
      clock = clock.add(const Duration(seconds: 25));
      final session = engine.beginFlagReview()!;
      await engine.stop();

      expect(session.isClosed, isTrue);
      expect(recorder.windows, hasLength(1),
          reason: 'replayed audio is never judged');
      expect(engine.isRunning, isFalse);
    });

    test('a final phase past its ceiling is abandoned and logged, teardown '
        'continues and stop reports no error', () async {
      final logs = _captureDebugPrint();
      final events = <String>[];
      final gate = Completer<void>();
      var transcribeCalls = 0;
      var parkedDone = false;
      final engine = _buildEngine(
        tmpDir: tmpDir,
        recorder: _LengthAwareRecorder(clock: () => clock),
        now: () => clock,
        eventLog: events,
        cycleInterval: const Duration(milliseconds: 30),
        finalPhaseTimeout: const Duration(milliseconds: 100),
        // The inbox sweep queues behind the parked decode on the chain.
        teardownStepTimeout: const Duration(milliseconds: 100),
        transcribe:
            ({required model, required audioPath, required language}) async {
          if (++transcribeCalls == 1) {
            await gate.future;
            parkedDone = true;
          }
          return 'Hä? Was?';
        },
      );
      await engine.start();
      await _waitUntil(() => transcribeCalls == 1);

      await expectLater(
          engine.stop().timeout(const Duration(seconds: 5)), completes);
      expect(engine.isRunning, isFalse);
      expect(engine.status.value.finishing, isFalse);
      expect(events, contains('classifier release'));
      expect(logs.join('\n'),
          contains('final phase "finish cycles" still not done after 100 ms'));

      // Let the abandoned cycle run out inside the test.
      gate.complete();
      await _waitUntil(() => parkedDone);
    });

    test('status reports finishing during the final phase and not-running '
        'after it', () async {
      final gate = Completer<void>();
      var transcribeCalls = 0;
      final engine = _buildEngine(
        tmpDir: tmpDir,
        recorder: _LengthAwareRecorder(clock: () => clock),
        now: () => clock,
        transcribe:
            ({required model, required audioPath, required language}) async {
          if (++transcribeCalls == 2) await gate.future;
          return 'Hä? Was?';
        },
      );
      await engine.start();
      expect(engine.status.value.finishing, isFalse);
      await engine.runOnce();
      clock = clock.add(const Duration(seconds: 25));

      final stopping = engine.stop();
      await _waitUntil(() => transcribeCalls == 2);
      expect(engine.status.value.running, isTrue);
      expect(engine.status.value.finishing, isTrue);
      expect(engine.status.value,
          isNot(engine.status.value.copyWith(finishing: false)));

      gate.complete();
      await stopping;
      expect(engine.status.value.running, isFalse);
      expect(engine.status.value.finishing, isFalse);
      expect(engine.status.value.stopReason, EngineStopReason.operator);
    });

    test('the final cycle is recorded as final, the cycles before it are not',
        () async {
      final spy = _SpySessionRecorder(tmpDir);
      final engine = _buildEngine(
        tmpDir: tmpDir,
        recorder: _LengthAwareRecorder(clock: () => clock),
        analysis: analysis,
        now: () => clock,
        sessionRecorder: spy,
        testSessionRecordingEnabled: true,
      );
      await engine.start();
      await engine.runOnce();
      clock = clock.add(const Duration(seconds: 25));
      await engine.stop();
      await _waitUntil(() => spy.finals.length >= 2);

      expect(spy.finals, [false, true]);
    });

    test('a final cycle that fires writes its bundle from the audio held '
        'before the mic was released', () async {
      final spy = _SpySessionRecorder(tmpDir);
      final spyWriter = _SpyNuiWriter();
      final recorder = _LengthAwareRecorder(clock: () => clock)
        ..spanNeedsLiveMic = true
        ..nextSpan = _spanRead(
          requestedLength: const Duration(seconds: 180),
          coveredLength: const Duration(seconds: 180),
        );
      final engine = _buildEngine(
        tmpDir: tmpDir,
        settings: const AppSettings(
          nuiPersistenceEnabled: true,
          retrospectWindowSeconds: 60,
        ),
        recorder: recorder,
        analysis: analysis,
        nuiWriter: spyWriter,
        now: () => clock,
        sessionRecorder: spy,
        testSessionRecordingEnabled: true,
      );
      await engine.start();
      await engine.runOnce();
      expect(spyWriter.captureCalls, 1);
      clock = clock.add(const Duration(seconds: 25));
      await engine.stop();
      await _waitUntil(() => spy.cycles.length >= 2);

      expect(spyWriter.captureCalls, 2);
      // Retrospect plus the 30 s window, all of it inside the copy.
      expect(spyWriter.lastSpan!.coveredLength, const Duration(seconds: 90));
      expect(spyWriter.lastPointOfTime, clock);
      final events = await analysis.store.events();
      expect(events, hasLength(2));
      expect(events.every((e) => e.nuiRef != null), isTrue);
      expect(spy.cycles.last.outcome, SessionRecorder.outcomeFired);
      expect(spy.finals.last, isTrue);
    });

    test('a cycle in flight at stop that fires still writes its bundle',
        () async {
      final gate = Completer<void>();
      var transcribeCalls = 0;
      final spyWriter = _SpyNuiWriter();
      final recorder = _LengthAwareRecorder(clock: () => clock)
        ..spanNeedsLiveMic = true
        ..nextSpan = _spanRead(
          requestedLength: const Duration(seconds: 180),
          coveredLength: const Duration(seconds: 180),
        );
      final engine = _buildEngine(
        tmpDir: tmpDir,
        settings: const AppSettings(
          nuiPersistenceEnabled: true,
          retrospectWindowSeconds: 60,
        ),
        recorder: recorder,
        analysis: analysis,
        nuiWriter: spyWriter,
        now: () => clock,
        cycleInterval: const Duration(milliseconds: 30),
        transcribe:
            ({required model, required audioPath, required language}) async {
          if (++transcribeCalls == 1) await gate.future;
          return 'Hä? Was?';
        },
      );
      await engine.start();
      await _waitUntil(() => transcribeCalls == 1);

      final stopping = engine.stop();
      await _waitUntil(() => !recorder.isRecording);
      gate.complete();
      await stopping;

      expect(transcribeCalls, 1);
      expect(spyWriter.captureCalls, 1);
      final events = await analysis.store.events();
      expect(events.single.nuiRef, spyWriter.result.bundleName);
    });
  });

  // ------------------------------------------------------------------
  // ------------------------------------------------------------------
  group('DetectionEngine test-session recording', () {
    late AnalysisService analysis;

    setUp(() async {
      analysis = await _buildAnalysisService(tmpDir);
    });

    test('with the mode off, cycles are still recorded for the after-stop '
        'pass', () async {
      final spy = _SpySessionRecorder(tmpDir);
      final engine = _buildEngine(
        tmpDir: tmpDir,
        sessionRecorder: spy,
        testSessionRecordingEnabled: false,
      );
      await engine.start();
      await engine.runOnce();
      await engine.stop();

      expect(spy.sessions, isNotEmpty);
      expect(spy.cycles, isNotEmpty);
    });

    test('with the mode on, the session opens and each cycle is recorded',
        () async {
      final spy = _SpySessionRecorder(tmpDir);
      final engine = _buildEngine(
        tmpDir: tmpDir,
        sessionRecorder: spy,
        testSessionRecordingEnabled: true,
      );
      await engine.start();
      await engine.runOnce();
      await engine.runOnce();
      await engine.stop();
      await _waitUntil(() => spy.cycles.length >= 2);

      expect(spy.sessions, hasLength(1));
      expect(spy.cycles, hasLength(2));
      for (final cycle in spy.cycles) {
        expect(cycle.transcript, 'Hä? Was?');
      }
    });

    test('a speech-gated cycle is recorded, with an empty transcript',
        () async {
      final spy = _SpySessionRecorder(tmpDir);
      final engine = _buildEngine(
        tmpDir: tmpDir,
        sessionRecorder: spy,
        testSessionRecordingEnabled: true,
        speechDetector: FakeSpeechRegionDetector(const <SpeechRegion>[]),
      );
      await engine.start();
      await engine.runOnce();
      await engine.stop();
      await _waitUntil(() => spy.cycles.isNotEmpty);

      expect(spy.cycles, hasLength(1));
      expect(spy.cycles.single.outcome, SessionRecorder.outcomeSpeechGated);
      expect(spy.cycles.single.transcript, isEmpty);
      expect(spy.cycles.single.speech, Duration.zero);
    });

    test('a classified-clean cycle records the clean outcome', () async {
      final spy = _SpySessionRecorder(tmpDir);
      final engine = _buildEngine(
        tmpDir: tmpDir,
        sessionRecorder: spy,
        testSessionRecordingEnabled: true,
        llmReply: 'NO_TROUBLE',
        transcribe: ({required model, required audioPath, required language}) async =>
            'Schönes Wetter heute.',
      );
      await engine.start();
      await engine.runOnce();
      await engine.stop();
      await _waitUntil(() => spy.cycles.isNotEmpty);

      expect(spy.cycles.single.outcome, SessionRecorder.outcomeClean);
    });

    test('a trouble cycle with no bundle records difficult, one with a bundle '
        'records fired', () async {
      final noBundle = _SpySessionRecorder(tmpDir);
      // `_NoopRecorder` deliberately cannot span-read, so the auto-trigger
      // writes no bundle: classified difficult, uncaptured.
      final engineNoBundle = _buildEngine(
        tmpDir: tmpDir,
        analysis: analysis,
        sessionRecorder: noBundle,
        testSessionRecordingEnabled: true,
      );
      await engineNoBundle.start();
      await engineNoBundle.runOnce();
      await engineNoBundle.stop();
      await _waitUntil(() => noBundle.cycles.isNotEmpty);
      expect(noBundle.cycles.single.outcome, SessionRecorder.outcomeDifficult);

      final fired = _SpySessionRecorder(tmpDir);
      final spanRecorder = _FakeSpanRecorder()
        ..nextSpan = _spanRead(
          requestedOffset: Duration.zero,
          requestedLength: const Duration(seconds: 120),
          coveredOffset: Duration.zero,
          coveredLength: const Duration(seconds: 120),
        );
      final engineFired = _buildEngine(
        tmpDir: tmpDir,
        analysis: analysis,
        recorder: spanRecorder,
        nuiWriter: _SpyNuiWriter(),
        sessionRecorder: fired,
        testSessionRecordingEnabled: true,
      );
      await engineFired.start();
      await engineFired.runOnce();
      await engineFired.stop();
      await _waitUntil(() => fired.cycles.isNotEmpty);
      expect(fired.cycles.single.outcome, SessionRecorder.outcomeFired);
    });
  });

  // ------------------------------------------------------------------
  // ------------------------------------------------------------------
  group('DetectionEngine background model warmup', () {
    late _GatedGemma gemma;
    DetectionEngine build({Duration? teardown}) => _buildEngine(
          tmpDir: tmpDir,
          teardownStepTimeout: teardown,
          gemmaBuilder: (store) {
            gemma = _GatedGemma(spec: defaultLlmModel, store: store);
            return gemma;
          },
        );

    test('start returns running before the models are ready, with the step',
        () async {
      final engine = build();
      expect(await engine.start(), isA<StartedOk>());
      expect(engine.isRunning, isTrue);
      expect(engine.status.value.running, isTrue);
      expect(engine.status.value.startStep, StartStep.speechModel);
      await _waitUntil(() => gemma.warmUps == 1);
      expect(engine.status.value.running, isTrue);
      expect(engine.status.value.startStep, StartStep.textDownload);
      expect(engine.status.value.downloadedMb, 1);
      expect(gemma.warmUps, 1);

      gemma.gate.complete();
      await _waitUntil(() => engine.status.value.startStep == null);
      expect(engine.status.value.running, isTrue);
      expect(engine.status.value.startStep, isNull);
      await engine.stop();
    });

    test('a cycle waits for the models instead of failing', () async {
      final engine = build();
      await engine.start();
      var done = false;
      final cycle = engine.runOnce().whenComplete(() => done = true);
      await pumpEventQueue();
      expect(done, isFalse, reason: 'the cycle waits for the text model');

      gemma.gate.complete();
      final result = await cycle;
      expect(result.transcript.transcript, isNotEmpty);
      await engine.stop();
    });

    test('a failed warmup stops the session with the reason and error',
        () async {
      final engine = build();
      await engine.start();
      await _waitUntil(() => gemma.warmUps == 1);
      final cycle = engine.runOnce();
      final failed = expectLater(cycle, throwsA(anything));
      gemma.gate.completeError(LlmModelLoadException('boom'));
      await failed;
      await _waitUntil(() => engine.status.value.stopReason != null);

      expect(engine.isRunning, isFalse);
      expect(engine.status.value.running, isFalse);
      expect(engine.status.value.stopReason, EngineStopReason.modelUnavailable);
      expect(engine.modelError, isA<LlmModelLoadException>());
      expect(gemma.releases, greaterThan(0));
    });

    test('stop during the warmup returns at once and releases a late load',
        () async {
      final engine = build();
      await engine.start();
      await _waitUntil(() => gemma.warmUps == 1);
      var stopped = false;
      await engine.stop().whenComplete(() => stopped = true);
      expect(stopped, isTrue, reason: 'stop does not wait for the download');
      expect(engine.status.value.stopReason, EngineStopReason.operator);
      final releasedAtStop = gemma.releases;
      expect(releasedAtStop, greaterThan(0));

      gemma.gate.complete();
      await _waitUntil(() => gemma.releases > releasedAtStop);
      expect(gemma.releases, greaterThan(releasedAtStop),
          reason: 'a model landing after stop is released again');
      expect(engine.status.value.running, isFalse);
      expect(engine.status.value.startStep, isNull);
    });

    test('a cycle waiting at stop gives up', () async {
      final engine = build();
      await engine.start();
      final cycle = engine.runOnce();
      final failed = expectLater(cycle, throwsA(isA<StateError>()));
      await engine.stop();
      await failed;
    });
  });
}

/// A [RecordingSource] that honours `latestSnippet(length:)`: the snippet it
/// returns is exactly [length] long (clamped to [holds], the audio a real
/// ring buffer would still retain) and is stamped `capturedAt` from the
/// test's own clock. The judged-window tests need all three, because a window
/// is only observable through the snippet it produced.
class _LengthAwareRecorder implements RecordingSource, SpanReadableSource {
  /// Test clock, shared with the engine's `now:` seam.
  final DateTime Function() clock;

  /// How much audio the buffer still holds, the ceiling `extractSnippet`
  /// would impose in production.
  final Duration holds;

  /// Sample rate used to turn a requested [Duration] into a sample count.
  /// Low on purpose: a 60 s window at 16 kHz is a million samples per cycle
  /// and these tests run several.
  final int sampleRateHz;

  /// Every window this recorder served, in order.
  final windows = <({DateTime start, DateTime end})>[];

  /// Canned span for the auto-trigger path, as `_FakeSpanRecorder` does.
  SpanRead? nextSpan;

  /// When set, [readSpan] answers null once the recorder is stopped, as the
  /// production ring buffer does: `MicRecorder.stop()` clears it.
  bool spanNeedsLiveMic = false;

  /// Order log for the stop-order tests:
  /// 'recorder stop' is appended on every stop.
  final List<String>? events;

  /// Whether a start after the first one throws, as if another app held the mic.
  bool restartThrows = false;
  int startCount = 0;

  bool _started = false;

  _LengthAwareRecorder({
    required this.clock,
    this.holds = const Duration(seconds: 180),
    this.sampleRateHz = 200,
    this.events,
  });

  /// The stream reports its own death: recording stops, the buffer is left.
  void killStream() => _started = false;

  @override
  bool get isRecording => _started;

  @override
  Future<void> start() async {
    startCount++;
    if (startCount > 1 && restartThrows) {
      throw StateError('mic unavailable, held elsewhere');
    }
    _started = true;
  }

  @override
  Future<void> stop() async {
    events?.add('recorder stop');
    _started = false;
  }

  @override
  Future<void> dispose() async {}

  @override
  Future<AudioSnippet> latestSnippet({Duration? length}) async {
    final wanted = length ?? const Duration(seconds: 30);
    final served = wanted > holds ? holds : wanted;
    final end = clock();
    windows.add((start: end.subtract(served), end: end));
    return AudioSnippet(
      samples: _analysisReadySamples(
          samples: (served.inMilliseconds * sampleRateHz) ~/ 1000),
      sampleRateHz: sampleRateHz,
      capturedAt: end,
    );
  }

  @override
  SpanRead? readSpan({
    required Duration offsetFromNewest,
    required Duration length,
  }) =>
      spanNeedsLiveMic && !_started ? null : nextSpan;
}

/// A [SessionRecorder] that keeps every recorded cycle in memory instead of
/// touching disk, so an engine test can assert WHAT was recorded without
/// asserting the recorder's file layout (which its own test covers).
class _SpySessionRecorder extends SessionRecorder {
  final sessions = <DateTime>[];
  final cycles = <({String outcome, String transcript, Duration? speech})>[];

  /// The `isFinal` marker of every recorded cycle, in order.
  final finals = <bool>[];

  _SpySessionRecorder(Directory dir)
      : super(supportDirResolver: () async => dir);

  @override
  Future<void> beginSession(DateTime startUtc) async {
    sessions.add(startUtc);
  }

  @override
  Future<void> recordCycle({
    required AudioSnippet snippet,
    required DateTime windowStart,
    required DateTime windowEnd,
    required String outcome,
    Duration? detectedSpeech,
    String? gateReason,
    String rawTranscript = '',
    Map<String, Object?>? decision,
    double? rmsDbfs,
    bool? difficulty,
    bool isFinal = false,
    String? mic,
    int? sttMs,
    String? sttModel,
  }) async {
    finals.add(isFinal);
    cycles.add((
      outcome: outcome,
      transcript: rawTranscript,
      speech: detectedSpeech,
    ));
  }
}

/// An encoder that takes a while, so a cycle's write is still queued when
/// the engine's final cycle returns.
class _SlowEncoder implements SnippetEncoder {
  @override
  Future<EncodeResult> encodeToFile({
    required List<int> samples,
    required int sampleRateHz,
    required String outPathWithoutExtension,
  }) async {
    await Future<void>.delayed(const Duration(milliseconds: 300));
    final path = '$outPathWithoutExtension.wav';
    await File(path).writeAsBytes(const [0]);
    return EncodeResult(path: path, format: EncodeResult.formatWav);
  }
}
