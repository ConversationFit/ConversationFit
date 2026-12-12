/// Engine-side feature-flag wiring seams.
///
/// Every OFF state here must reuse an EXISTING null/absent seam rather than
/// introduce a code path, so these tests assert the OBSERVABLE effect of the
/// flag (no LLM wired, no bundle, no train call) plus a clean start/stop
/// teardown — not the flag plumbing itself.
///
/// The flags are compile-time `const`, so the engine reads them through
/// parameters that DEFAULT to the
/// consts: production call sites pass nothing, these tests pass both states.
///
/// Fakes are deliberately local copies of test/detection_engine_test.dart's
/// (Dart file-private `_`-prefixed classes can't be imported), trimmed to
/// what these cases need; that file stays untouched and green.
library;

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
import 'package:conversationfit/features/comprehension/comprehension_dispatcher.dart';
import 'package:conversationfit/features/comprehension/gemma_classifier.dart';
import 'package:conversationfit/features/comprehension/llm_model_config.dart';
import 'package:conversationfit/features/comprehension/llm_model_store.dart';
import 'package:conversationfit/features/nuis/nui_severity.dart';
import 'package:conversationfit/features/nuis/nui_writer.dart';
import 'package:conversationfit/features/nuis/snippet_encoder.dart';
import 'package:conversationfit/features/nuis/transcript_log.dart';
import 'package:conversationfit/features/learning/difficulty_model.dart';
import 'package:conversationfit/features/learning/difficulty_trainer.dart';
import 'package:conversationfit/features/learning/model_store.dart';
import 'package:conversationfit/features/settings/app_settings.dart';
import 'package:conversationfit/features/storage/analysis_store.dart';
import 'package:conversationfit/features/stt/stt_config.dart';
import 'package:conversationfit/features/stt/stt_engine.dart';
import 'package:conversationfit/features/stt/stt_inbox.dart';
import 'package:conversationfit/features/stt/stt_model_store.dart';
import 'package:conversationfit/features/stt/stt_serial.dart';
import 'package:conversationfit/features/stt/whisper_stt_engine.dart';
import 'package:flutter/services.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:whisper_ggml/whisper_ggml.dart';

class _FakeCaptureApi implements ForegroundTaskApi {
  bool running = false;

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
    running = true;
    return ServiceRequestSuccess();
  }

  @override
  Future<ServiceRequestResult> stopService() async {
    running = false;
    return ServiceRequestSuccess();
  }

  @override
  Future<bool> isRunningService() async => running;
}

/// Broadband-noise PCM16, long enough for the analysis pass to produce a finite
/// per-band SNR summary (`AnalysisEvent` rejects non-finite bands).
List<int> _analysisReadySamples({int samples = 4096, int seed = 7}) {
  final rng = math.Random(seed);
  return List<int>.generate(
      samples, (_) => ((rng.nextDouble() * 2 - 1) * 6000).round());
}

/// FFI [StoreBackend] for host-VM tests — plain sqlite3, no SQLCipher.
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

/// A real [AnalysisService]: the auto-capture and fine-tune seams both need a
/// real `analyze`/`persistEvent` round trip, not a fake. [withModelStore]
/// decides whether `stop()`'s fine-tune hook has anything to fire against.
Future<AnalysisService> _buildAnalysisService(
  Directory tmpDir, {
  bool withModelStore = false,
}) async {
  final store = AnalysisStore(
    backend: _FfiAnalysisBackend(),
    keyProvider: () async => 'engine-flags-test-key',
    path: '${tmpDir.path}/analysis.db',
  );
  await store.open();
  return AnalysisService(
    store: store,
    model: DifficultyModel.seeded(7),
    modelStore: withModelStore
        ? DifficultyModelStore('${tmpDir.path}/difficulty_model.json')
        : null,
  );
}

/// Spy [NuiWriter]: records `capture()` calls instead of touching disk,
/// so "no bundle was written" is an assertion rather than a filesystem check.
class _SpyNuiWriter extends NuiWriter {
  int captureCalls = 0;
  NuiTrigger? lastTrigger;
  NuiBundleResult result = const NuiBundleResult(
    bundleName: '21000116T030000Z-autodetected',
    bundleDirPath: '/fake/incidents/21000116T030000Z-autodetected',
    audioFormat: EncodeResult.formatWav,
  );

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
    captureCalls++;
    lastTrigger = trigger;
    return result;
  }

  @override
  Future<List<String>> enforceRetention({
    int cap = 50,
    String? keepBundle,
  }) async =>
      const [];
}

/// [RecordingSource] + [SpanReadableSource] over a real [RingBuffer] — the
/// auto-trigger's span read AND `beginFlagReview`'s frozen snapshot both need
/// a recorder that can actually produce a span, so one engine can exercise
/// both triggers. Low, test-chosen buffer sample rate keeps spans light.
class _BufferBackedRecorder implements RecordingSource, SpanReadableSource {
  final RingBuffer buffer;
  bool _started = false;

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
        samples: _analysisReadySamples(),
        sampleRateHz: micSampleRateHz,
        capturedAt: DateTime.now(),
      );

  @override
  SpanRead readSpan({
    required Duration offsetFromNewest,
    required Duration length,
  }) =>
      buffer.readSpan(offsetFromNewest: offsetFromNewest, length: length);
}

/// A [_BufferBackedRecorder] whose stop waits on [release], so a test can
/// look at the engine while its stop is still in progress.
class _SlowStopRecorder extends _BufferBackedRecorder {
  final Completer<void> release = Completer<void>();

  _SlowStopRecorder(super.buffer);

  @override
  Future<void> stop() async {
    await release.future;
    await super.stop();
  }
}

_BufferBackedRecorder _bufferRecorder({
  int sampleRateHz = 1000,
  int windowSeconds = 60,
  int fillSeconds = 40,
}) {
  final buffer = RingBuffer(
    windowSize: Duration(seconds: windowSeconds),
    sampleRateHz: sampleRateHz,
  );
  buffer.push(
      List<int>.generate(sampleRateHz * fillSeconds, (i) => 1 + (i % 100)));
  return _BufferBackedRecorder(buffer);
}

/// Builds a raw engine with every platform edge faked, threading the
/// engine-side flags exactly as the production factories do.
///
/// [slmClassification] mirrors [DetectionEngine.production]'s own OFF wiring:
/// no [GemmaClassifier] is constructed at all (nothing can stage or warm a
/// model that doesn't exist) and the dispatcher is handed `llmClassify: null`,
/// the stage's own absent seam, the same wiring production uses,
/// so this can't drift from it.
DetectionEngine _buildEngine({
  required Directory tmpDir,
  AppSettings settings = const AppSettings(nuiPersistenceEnabled: true),
  AnalysisService? analysis,
  RecordingSource? recorder,
  // Defaults to a spy, never the real [NuiWriter]: the default recorder
  // CAN span-read, so a difficult cycle would otherwise reach a writer that
  // needs `path_provider` under `flutter test`. The engine catches and logs
  // that, so it costs no test correctness — it just makes every case hermetic
  // instead of leaning on a swallowed failure.
  NuiWriter? nuiWriter,
  DifficultyTrainerHook? trainDifficulty,
  // A trouble verdict must quote a phrase present in the transcript;
  // the default transcript is 'Hä? Was?', so this is a SUPPORTED trouble
  // verdict.
  String llmReply = 'TROUBLE: "Hä?"',
  String transcript = 'Hä? Was?',
  bool slmClassification = true,
  bool autoNuiCapture = true,
  bool difficultyFineTune = true,
}) {
  final permission = MicPermission(
    checker: () async => PermissionStatus.denied,
    requester: () async => PermissionStatus.granted,
  );
  final capture = CaptureService(api: _FakeCaptureApi());

  // Pre-stage a fake STT model, already marked active for the q5_1 spec, so
  // warmUp short-circuits.
  final modelDir = Directory('${tmpDir.path}/models')..createSync();
  File('${modelDir.path}/ggml-tiny.bin').writeAsBytesSync(const [0]);
  File('${modelDir.path}/ggml-tiny.bin.variant')
      .writeAsStringSync(SttQuantization.q5_1.fileSuffix);

  final sttChain = SttSerialChain();
  final inbox = SttInbox(cacheDirResolver: () async => tmpDir, chain: sttChain);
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
    chain: sttChain,
    transcribe: ({required model, required audioPath, required language}) async =>
        transcript,
  );

  GemmaClassifier? gemma;
  if (slmClassification) {
    // Pre-stage a fake LLM model — only the ON path has anything to stage.
    File('${modelDir.path}/${defaultLlmModel.fileName}')
        .writeAsBytesSync(const [0]);
    gemma = GemmaClassifier(
      spec: defaultLlmModel,
      store: LlmModelStore(
        supportDirResolver: () async => modelDir,
        downloadBytes: (_) async => throw 'no network in test',
        loadAsset: (_) async => throw 'no assets in test',
      ),
      llmTextCall: (prompt) async => llmReply,
    );
  }
  final dispatcher = ComprehensionDispatcher(
    llmClassify:
        gemma == null ? null : buildLlmClassifyCall(gemma.classifyRaw),
  );

  return DetectionEngine(
    permission: permission,
    capture: capture,
    sttInbox: inbox,
    recorder: recorder ?? _bufferRecorder(),
    stt: stt,
    gemma: gemma,
    dispatcher: dispatcher,
    // One chain for the inbox, whisper AND the engine (see [DetectionEngine]).
    sttChain: sttChain,
    analysis: analysis,
    settings: settings,
    nuiWriter: nuiWriter ?? _SpyNuiWriter(),
    trainDifficulty: trainDifficulty,
    autoNuiCapture: autoNuiCapture,
    difficultyFineTune: difficultyFineTune,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // The `DetectionEngine.production()` factory tests below construct a real
  // `record` AudioRecorder (never started); its constructor fires an
  // unawaited platform-channel "create" call that needs a mock handler under
  // `flutter test` — same technique as test/detection_engine_test.dart.
  const recordChannel = MethodChannel('com.llfbandit.record/messages');
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(recordChannel, (call) async => null);

  late Directory tmpDir;

  setUp(() async {
    tmpDir = await Directory.systemTemp.createTemp('engine_flags_test_');
  });

  tearDown(() async {
    if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
  });

  // FeatureFlags.slmClassification off:
  // a cycle produces a rule-based classification and no LLM model load is
  // attempted; the dispatcher uses its rule fallback.
  group('slmClassification off', () {
    test('the production factory constructs no Gemma classifier at all', () {
      // Nothing can stage, download, or warm a model that was never built —
      // this is the whole "no GPU/RAM footprint" guarantee, asserted at the
      // wiring seam rather than by watching for a download that can't happen.
      expect(DetectionEngine.production(slmClassification: false).hasSlmClassifier,
          isFalse);
      expect(DetectionEngine.production().hasSlmClassifier, isTrue);
    });

    test('a cycle classifies through the rule fallback, and teardown is clean',
        () async {
      final analysis = await _buildAnalysisService(tmpDir);
      addTearDown(analysis.dispose);

      final engine = _buildEngine(
        tmpDir: tmpDir,
        analysis: analysis,
        slmClassification: false,
        // 'hä' is a default trouble cue, so the RULE classifier — and only it
        // — can produce this verdict; an LLM verdict would be `source: llm`.
        transcript: 'Hä? Was?',
      );
      expect(engine.hasSlmClassifier, isFalse);

      expect(await engine.start(), isA<StartedOk>());
      final result = await engine.runOnce();

      expect(result.classification.source, sourceRuleFallback);
      expect(result.classification.source, isNot(sourceLlm));
      expect(result.classification.trouble, isTrue);
      expect(result.classification.evidence, 'hä');

      // ...and the recorded reason is `llm_disabled`, not `llm_unparseable`.
      // The OFF
      // wiring used to reach the fallback by handing the dispatcher a callback
      // that returned the empty string, so every cycle of a flag-off session
      // claimed the model had emitted nothing recognisable, a statement about
      // a model that was never built, and indistinguishable in the recorded
      // data from a genuinely broken one.
      expect(result.classification.reason, reasonLlmDisabled);
      expect(result.classification.reason, isNot(reasonLlmUnparseable));

      // Start/stop teardown completes without error even with no Gemma to
      // warm up or release (spec: "capture teardown SHALL complete cleanly in
      // every flag combination").
      await engine.stop();
      await engine.dispose();
      expect(engine.isRunning, isFalse);
    });

    test('the OFF wiring hands the dispatcher no LLM call at all', () async {
      // The stage is gated through its own absent seam: the OFF wiring passes
      // `llmClassify: null`, so "the LLM is never called" is not a promise a
      // flag keeps, it is the absence of anything callable. This is the same
      // construction `_buildEngine` above hands the engine when the flag is
      // off, and it answers from the rule classifier with `llm_disabled` as its
      // first branch.
      //
      // It used to be a placeholder callback the required non-null parameter
      // forced the OFF wiring to invent, kept unreachable by a `llmDisabled`
      // bool. Pinned here through the null seam so the OFF path cannot
      // quietly go back to faking an answer.
      final dispatcher = ComprehensionDispatcher(llmClassify: null);

      final result = await dispatcher
          .classify(const SttResult(transcript: 'Hä? Was?', latencyMs: 0));

      expect(result.source, sourceRuleFallback);
      expect(result.reason, reasonLlmDisabled);
    });

    test('with the flag ON the same cycle still classifies through the LLM',
        () async {
      final analysis = await _buildAnalysisService(tmpDir);
      addTearDown(analysis.dispose);

      final engine = _buildEngine(tmpDir: tmpDir, analysis: analysis);
      await engine.start();
      final result = await engine.runOnce();
      await engine.stop();

      expect(result.classification.source, sourceLlm);
    });
  });

  // FeatureFlags.speechGate: OFF reuses the raw constructor's
  // existing `speechDetector: null` (gate disabled) seam.
  group('speechGate off', () {
    test('the production factory wires no speech detector', () {
      expect(DetectionEngine.production(speechGate: false).hasSpeechGate, isFalse);
      expect(DetectionEngine.production().hasSpeechGate, isTrue);
    });
  });

  // FeatureFlags.autoDetectionCycles: OFF reuses the raw
  // constructor's existing `cycleInterval: null` (no timer) seam, and wins
  // over an explicit interval: the flag is the operator's build-time
  // decision that nothing runs on its own.
  group('autoDetectionCycles off', () {
    test('the production factory schedules no periodic cycle timer', () {
      expect(DetectionEngine.production(autoDetectionCycles: false).cycleInterval,
          isNull);
      expect(
          DetectionEngine.production(
            autoDetectionCycles: false,
            cycleInterval: const Duration(seconds: 45),
          ).cycleInterval,
          isNull);
      // Control: default derives the settings cadence, exactly as before.
      expect(DetectionEngine.production().cycleInterval,
          const Duration(seconds: 30));
    });
  });

  // FeatureFlags.autoNuiCapture, auto capture off and manual
  // on: no bundle for the auto trigger, while a manual flag
  // still persists one.
  group('autoNUICapture off', () {
    const settings = AppSettings(
      nuiPersistenceEnabled: true,
      rollingWindowSeconds: 60,
      retrospectWindowSeconds: 10,
    );

    test('a difficult cycle writes NO bundle, while a manual flag still does',
        () async {
      final analysis = await _buildAnalysisService(tmpDir);
      addTearDown(analysis.dispose);
      final spyWriter = _SpyNuiWriter();

      final engine = _buildEngine(
        tmpDir: tmpDir,
        settings: settings,
        analysis: analysis,
        recorder: _bufferRecorder(fillSeconds: 40),
        nuiWriter: spyWriter,
        autoNuiCapture: false,
      );
      await engine.start();

      // Difficult cycle + persistence ON: the ONLY thing suppressing the
      // bundle is the flag.
      final result = await engine.runOnce();
      expect(result.classification.trouble, isTrue);
      expect(spyWriter.captureCalls, 0);

      // The cycle's event is still persisted — a disabled feature skips a
      // stage, it never drops data (spec: "Disabling features never destroys
      // data or breaks invariants") — just without a bundle reference.
      final afterCycle = await analysis.store.events();
      expect(afterCycle, hasLength(1));
      expect(afterCycle.single.difficulty, isTrue);
      expect(afterCycle.single.nuiRef, isNull);

      // Manual flagging is completely unaffected by this flag.
      final session = engine.beginFlagReview()!;
      final ref = await session.confirmAt(const Duration(seconds: 30));

      expect(spyWriter.captureCalls, 1);
      expect(spyWriter.lastTrigger, NuiTrigger.manualflag);
      expect(ref, spyWriter.result.bundleName);

      await engine.stop();
      await engine.dispose();
      expect(engine.isRunning, isFalse);
    });

    test('with the flag ON the same cycle writes an autodetected bundle',
        () async {
      final analysis = await _buildAnalysisService(tmpDir);
      addTearDown(analysis.dispose);
      final spyWriter = _SpyNuiWriter();

      final engine = _buildEngine(
        tmpDir: tmpDir,
        settings: settings,
        analysis: analysis,
        recorder: _bufferRecorder(fillSeconds: 40),
        nuiWriter: spyWriter,
      );
      await engine.start();
      await engine.runOnce();
      await engine.stop();

      expect(spyWriter.captureCalls, 1);
      expect(spyWriter.lastTrigger, NuiTrigger.autodetected);
    });
  });

  // FeatureFlags.difficultyFineTune: OFF skips the train-on-stop
  // hook; teardown is otherwise identical and the checkpoint is untouched.
  group('difficultyFineTune off', () {
    test('stop() fires no train hook, and teardown still completes', () async {
      final analysis = await _buildAnalysisService(tmpDir, withModelStore: true);
      addTearDown(analysis.dispose);

      var calls = 0;
      final engine = _buildEngine(
        tmpDir: tmpDir,
        analysis: analysis,
        difficultyFineTune: false,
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
      await engine.dispose();

      expect(calls, 0);
      expect(engine.isRunning, isFalse);
    });

    test('with the flag ON stop() still fires the hook exactly once', () async {
      final analysis = await _buildAnalysisService(tmpDir, withModelStore: true);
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

      expect(calls, 1);
    });
  });

  // A flag review opened while stop runs would
  // outlive the stop, since the stop already closed any open review.
  group('flag review during stop', () {
    test('beginFlagReview returns null while stop is in progress', () async {
      final buffer = RingBuffer(
        windowSize: const Duration(seconds: 60),
        sampleRateHz: 1000,
      );
      buffer.push(List<int>.generate(1000 * 40, (i) => 1 + (i % 100)));
      final recorder = _SlowStopRecorder(buffer);
      final engine = _buildEngine(
        tmpDir: tmpDir,
        recorder: recorder,
        difficultyFineTune: false,
      );
      await engine.start();
      final open = engine.beginFlagReview();
      expect(open, isNotNull, reason: 'a running engine opens a review');
      await open!.close();

      final stopping = engine.stop();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(engine.isRunning, isTrue,
          reason: 'stop has not finished yet');
      expect(engine.beginFlagReview(), isNull);

      recorder.release.complete();
      await stopping;
      expect(engine.isRunning, isFalse);
      await engine.dispose();
    });
  });
}
