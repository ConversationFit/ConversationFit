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
import 'package:conversationfit/features/comprehension/comprehension_dispatcher.dart';
import 'package:conversationfit/features/comprehension/gemma_classifier.dart';
import 'package:conversationfit/features/comprehension/llm_model_config.dart';
import 'package:conversationfit/features/comprehension/llm_model_store.dart';
import 'package:conversationfit/features/nuis/buffer_replay_player.dart';
import 'package:conversationfit/features/nuis/nui_writer.dart';
import 'package:conversationfit/features/nuis/snippet_encoder.dart';
import 'package:conversationfit/features/learning/difficulty_model.dart';
import 'package:conversationfit/features/settings/app_settings.dart';
import 'package:conversationfit/features/storage/analysis_store.dart';
import 'package:conversationfit/features/stt/stt_config.dart';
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

import 'disk_write_audit.dart';
import 'synthetic_pipeline.dart';

/// Privacy checks for replay-based flag review, extending the
/// two-branch persistence matrix (nui_persistence_matrix_test.dart) with
/// the review session's own disk/cycle posture:
///
///   - Opening a review, scrubbing (`previewAt`) it, and rendering the replay
///     WAV the way the review surface does must write NOTHING to disk — only
///     `confirmAt` may write, and only the confirmed bundle (plus its
///     `incidents_tmp/` staging).
///   - While a review is open, the engine's periodic cycle timer keeps
///     ticking but must not run a single classification cycle — so replayed
///     audio picked up by the mic can never reach the auto-trigger path, even
///     with a fake classifier that would flag every cycle as trouble.
///
/// [EngineDrivenPipeline] (synthetic_pipeline.dart) drives the REAL
/// [DetectionEngine]; its `flag()` helper is being migrated to the session
/// API by a concurrent change, so these tests drive `pipeline.engine`'s
/// [DetectionEngine.beginFlagReview]/[FlagReviewSession.previewAt]/
/// [FlagReviewSession.confirmAt] directly instead of going through it.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // Same deterministic WAV-fallback wiring as nui_persistence_matrix_
  // test.dart: no platform AAC codec under `flutter test`, so a null reply
  // drives the writer's WAV fallback.
  setUpAll(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel(AacMethodChannelEncoder.channelName),
      (call) async => null,
    );
  });

  late Directory tmpDir;

  setUp(() async {
    tmpDir = await Directory.systemTemp.createTemp('flag_review_privacy_');
  });

  tearDown(() async {
    if (!await tmpDir.exists()) return;
    // Defence in depth against a straggling detached async write (see the
    // cycle-suspension test's own grace delay after `stop()` for the root
    // cause): a bounded retry rather than a bare delete, so a transient
    // "directory not empty" from a write that lands a beat late doesn't
    // flake the suite, while a genuinely stuck delete still surfaces.
    for (var attempt = 0; ; attempt++) {
      try {
        await tmpDir.delete(recursive: true);
        return;
      } on FileSystemException {
        if (attempt >= 2) rethrow;
        await Future.delayed(const Duration(milliseconds: 150));
      }
    }
  });

  List<RecordedWrite> attributedTo(DiskWriteAudit audit, String module) =>
      audit.writes.where((w) => w.attributedModule == module).toList();

  group('Replay never touches disk (NUI-capture spec scenario)', () {
    test(
        'begin -> scrub previewAt at several positions -> render the replay '
        'WAV is write-free; only confirmAt writes, confined to the allowlist',
        () async {
      final pipeline = await EngineDrivenPipeline.build(
        tmpRoot: tmpDir,
        persistenceEnabled: true,
        retrospectWindowSeconds: 1,
      );
      addTearDown(pipeline.dispose);

      final audit = DiskWriteAudit(allowedPathPrefixes: [
        pipeline.sttInboxPrefix,
        pipeline.nuisPrefix,
        pipeline.nuisTmpPrefix,
      ]);

      late int writesAtOpen;
      late int writesAfterReplay;
      String? ref;

      await IOOverrides.runZoned(
        () async {
          await pipeline.start();
          final session = pipeline.engine.beginFlagReview()!;
          writesAtOpen = audit.writes.length;

          final total = session.snapshotLength;
          expect(total, greaterThan(Duration.zero),
              reason: 'guard against a vacuous pass: there must be real '
                  'audio in the frozen snapshot to review');
          expect(session.snapshotSamples, isNotEmpty);

          // Scrub several positions across the frozen snapshot, the way the
          // review UI's scrubber does.
          for (final frac in [0.0, 0.2, 0.5, 0.8, 1.0]) {
            final position = Duration(
              microseconds: (total.inMicroseconds * frac).round(),
            );
            final preview = session.previewAt(position);
            expect(preview, isNotNull);
          }

          // Render the replay WAV exactly the way the review surface does —
          // the player seam's pure render path — WITHOUT instantiating the
          // platform player (which cannot run in a host test anyway).
          final wav = renderSnapshotWav(
            samples: session.snapshotSamples,
            sampleRateHz: session.sampleRateHz,
          );
          expect(wav, isNotEmpty);

          // The whole review/replay phase, up to (but not including) the
          // confirm, must be write-free.
          writesAfterReplay = audit.writes.length;

          final mid = Duration(
            microseconds: (total.inMicroseconds * 0.5).round(),
          );
          ref = await session.confirmAt(mid);

          await pipeline.stop();
        },
        createFile: audit.createFile,
      );

      // Phase 1 (begin through scrub/render, before confirm): write-free.
      expect(writesAfterReplay, writesAtOpen,
          reason: 'opening the review, scrubbing previewAt, and rendering '
              'the replay WAV must not write anything to disk — the review/'
              'replay phase itself is write-free');

      // Phase 2 (confirmAt): every write resolves inside the allowlist.
      if (audit.violations.isNotEmpty) {
        final report = audit.violations
            .map((w) => '  - [${w.attributedModule}] ${w.path}')
            .join('\n');
        fail('flag-review disk allowlist violated:\n$report\n'
            'allowed prefixes: ${audit.allowedPathPrefixes}');
      }

      expect(ref, isNotNull,
          reason: 'confirmAt with persistence enabled must write a bundle');
      final nuisWrites = attributedTo(audit, 'nuis');
      expect(nuisWrites, isNotEmpty,
          reason: 'confirmAt must have written the manualflag bundle — '
              'guards against a vacuous pass');
      for (final w in nuisWrites) {
        expect(w.path, startsWith(pipeline.nuisTmpPrefix),
            reason: 'a bundle is assembled in incidents_tmp/ then renamed '
                'into incidents/, so writes are observed in the staging dir');
      }
      final writtenBasenames =
          nuisWrites.map((w) => w.path.split('/').last).toSet();
      expect(
        writtenBasenames,
        containsAll(<String>{'audio.wav', 'transcript.txt', 'snapshot.json'}),
      );

      // The confirmed bundle is the only manual bundle, and it is what was
      // auditioned — the frozen snapshot, not a fresh live-buffer read.
      // stop() then judges the audio no cycle had judged yet as one final
      // cycle, which may add an autodetected
      // bundle of its own: that is the final cycle, not the flag.
      final names = await pipeline.nuiWriter.listBundleNames();
      final manual = names.where((n) => n.endsWith('-manualflag')).toList();
      expect(manual, hasLength(1));
      expect(manual.single, ref);
      expect(
          names.where((n) =>
              !n.endsWith('-manualflag') && !n.endsWith('-autodetected')),
          isEmpty);
    });
  });

  group('Flagging with persistence disabled (matrix OFF-branch style)', () {
    test(
        'begin -> confirmAt persists the source:user event only — zero '
        'NUIs writes, incidents/ never created', () async {
      final pipeline = await EngineDrivenPipeline.build(
        tmpRoot: tmpDir,
        persistenceEnabled: false,
        retrospectWindowSeconds: 1,
      );
      addTearDown(pipeline.dispose);

      final audit = DiskWriteAudit(allowedPathPrefixes: [
        pipeline.sttInboxPrefix,
      ]);

      String? ref;
      await IOOverrides.runZoned(
        () async {
          await pipeline.start();
          final session = pipeline.engine.beginFlagReview()!;
          final total = session.snapshotLength;
          session.previewAt(total);
          ref = await session.confirmAt(total);
          await pipeline.stop();
        },
        createFile: audit.createFile,
      );

      expect(ref, isNull,
          reason: 'persistence OFF: confirmAt must not write a bundle');

      if (audit.violations.isNotEmpty) {
        final report = audit.violations
            .map((w) => '  - [${w.attributedModule}] ${w.path}')
            .join('\n');
        fail('persistence-OFF flag review wrote outside the allowlist:\n'
            '$report');
      }
      expect(attributedTo(audit, 'nuis'), isEmpty,
          reason: 'persistence OFF must not invoke the NUI writer');

      final nuisDir = Directory('${tmpDir.path}/incidents');
      final live =
          nuisDir.existsSync() ? nuisDir.listSync() : const [];
      expect(live, isEmpty,
          reason: 'the NUI tree must never be created with persistence '
              'OFF');

      // The flag's own event. stop() also judges the audio no cycle had
      // judged yet as one final cycle, which
      // persists a detector event of its own; only the user event is the
      // flag's.
      final events = (await pipeline.store.events())
          .where((e) => e.source == EventSource.user)
          .toList();
      expect(events, hasLength(1));
      expect(events.single.difficulty, isTrue);
      expect(events.single.nuiRef, isNull);
    });
  });

  group('No auto-trigger from replayed audio (cycle suspension)', () {
    test(
        'cycles + classification stay frozen and zero disk writes of any '
        'kind occur while a review is open, across >=4 tick intervals — '
        'even with a fake that flags every cycle as trouble; both resume '
        'after close()', () async {
      var transcribeCalls = 0;
      final harness = await _CycleGatedEngineHarness.build(
        tmpRoot: tmpDir,
        cycleInterval: const Duration(milliseconds: 100),
        onTranscribe: () => transcribeCalls++,
      );
      addTearDown(harness.engine.dispose);

      final audit = DiskWriteAudit(allowedPathPrefixes: [
        harness.sttInboxPrefix,
        harness.nuisPrefix,
        harness.nuisTmpPrefix,
      ]);

      await IOOverrides.runZoned(
        () async {
          await harness.engine.start();

          // Cycles accumulate normally before any review opens — and since
          // the fake classifier flags trouble:true with persistence on,
          // each cycle also auto-triggers a bundle write. Guards against a
          // vacuous pass: proves the harness genuinely drives auto-
          // detection before asserting it stops.
          await Future.delayed(const Duration(milliseconds: 350));
          expect(transcribeCalls, greaterThanOrEqualTo(1));
          expect(attributedTo(audit, 'nuis'), isNotEmpty,
              reason: 'guard against a vacuous pass: the trouble-classifying '
                  'fake must have auto-triggered at least once before the '
                  'review opens');

          final session = harness.engine.beginFlagReview()!;
          // Let any cycle already in flight at begin finish.
          await Future.delayed(const Duration(milliseconds: 150));
          final callsAtSuspend = transcribeCalls;
          final writesAtSuspend = audit.writes.length;

          // Across at least 4 tick intervals (400 ms at 100 ms cadence),
          // nothing may move: no cycle runs (classify/count frozen) and no
          // disk write of any kind occurs — in particular no NUIs-
          // attributed write, i.e. no auto-trigger fires — even though the
          // fake classifier would flag every cycle as trouble were it
          // allowed to run.
          await Future.delayed(const Duration(milliseconds: 450));
          expect(transcribeCalls, callsAtSuspend,
              reason: 'no classification cycle may run while the review is '
                  'open');
          expect(audit.writes.length, writesAtSuspend,
              reason: 'no disk write of any kind may occur while the review '
                  'is open — in particular, no auto-trigger bundle');

          await session.close();

          // Cycles resume after close(): classification (and, since
          // persistence stays on and the fake stays trouble:true, the
          // auto-trigger writer) both start moving again.
          await Future.delayed(const Duration(milliseconds: 350));
          expect(transcribeCalls, greaterThan(callsAtSuspend),
              reason: 'cycles must resume once the review closes');

          await harness.engine.stop();
          // stop() cancels the periodic timer but — by design (see its
          // doc) — does not await a cycle that was already mid-flight when
          // cancelled; the reentrancy guard allows at most one such
          // straggler. Give it a moment to finish its (fast, synthetic)
          // NUI-writer/store tail here, inside the audited zone,
          // rather than letting it race this test's own tmpDir teardown.
          await Future.delayed(const Duration(milliseconds: 300));
        },
        createFile: audit.createFile,
      );

      if (audit.violations.isNotEmpty) {
        final report = audit.violations
            .map((w) => '  - [${w.attributedModule}] ${w.path}')
            .join('\n');
        fail('cycle-suspension disk allowlist violated:\n$report');
      }
    });
  });
}

/// FFI [StoreBackend] for host-VM tests — plain sqlite3, no SQLCipher native
/// lib required (same pattern as EngineDrivenPipeline's own `_FfiStoreBackend`
/// in synthetic_pipeline.dart; duplicated here rather than imported since
/// it's file-private there and this file must not modify that class).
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

/// Inert foreground-task API — same role as synthetic_pipeline.dart's
/// `_NoopForegroundTaskApi`, duplicated for the same reason as
/// [_FfiStoreBackend] above.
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

/// A short synthetic PCM16 broadband-noise buffer — long enough for the analysis
/// analysis pass's deficit-SNR window to produce finite (non `-inf`) per-band
/// values. Mirrors synthetic_pipeline.dart's `_analysisReadyNoise`/
/// detection_engine_test.dart's `_analysisReadySamples`.
List<int> _analysisReadyNoise({int count = 32000, int seed = 7}) {
  final rng = math.Random(seed);
  return List<int>.generate(
      count, (_) => ((rng.nextDouble() * 2 - 1) * 6000).round());
}

/// Recorder fake implementing [SpanReadableSource] over a REAL [RingBuffer]
/// holding synthetic broadband noise — the capability `beginFlagReview` and
/// the auto-trigger path both require. Mirrors synthetic_pipeline.dart's
/// `_RingBufferSpanRecorder`, duplicated for the same reason as
/// [_FfiStoreBackend] above.
class _NoisyRingBufferRecorder implements RecordingSource, SpanReadableSource {
  final RingBuffer _buffer = RingBuffer(
    windowSize: const Duration(seconds: 60),
    sampleRateHz: micSampleRateHz,
  );
  bool _started = false;

  _NoisyRingBufferRecorder() {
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

/// A [DetectionEngine] wired the same way [EngineDrivenPipeline] is (real
/// analysis store, real tmp-rooted [NuiWriter], a trouble-always
/// dispatcher, persistence on), but with an explicit [cycleInterval] and a
/// counting `transcribe` callback — capabilities [EngineDrivenPipeline.build]
/// deliberately doesn't expose (a concurrent change is mid-flight migrating
/// its `flag()` helper, and this file must not touch that class). Built
/// directly here per the task's own allowance: "build the engine the same
/// way the matrix test does."
class _CycleGatedEngineHarness {
  final DetectionEngine engine;
  final Directory tmpRoot;

  _CycleGatedEngineHarness._({required this.engine, required this.tmpRoot});

  String get sttInboxPrefix => '${tmpRoot.path}/$sttInboxDirName/';
  String get nuisPrefix =>
      '${tmpRoot.path}/${NuiWriter.nuisDirName}/';
  String get nuisTmpPrefix =>
      '${tmpRoot.path}/${NuiWriter.tmpDirName}/';

  static Future<_CycleGatedEngineHarness> build({
    required Directory tmpRoot,
    required Duration cycleInterval,
    required void Function() onTranscribe,
  }) async {
    final modelDir = Directory('${tmpRoot.path}/models')..createSync();
    File('${modelDir.path}/ggml-tiny.bin').writeAsBytesSync(const [0, 0, 0]);
    File('${modelDir.path}/ggml-tiny.bin.variant')
        .writeAsStringSync(SttQuantization.q5_1.fileSuffix);

    final sttChain = SttSerialChain();
    final inbox =
        SttInbox(cacheDirResolver: () async => tmpRoot, chain: sttChain);
    final sttStore = SttModelStore(
      modelDirResolver: () async => modelDir.path,
      downloadBytes: (_) async => throw 'audit: no network allowed',
      loadAsset: (_) async => throw 'audit: no assets in test',
    );
    final stt = WhisperSttEngine(
      spec: const SttModelSpec(
        model: WhisperModel.tiny,
        quantization: SttQuantization.q5_1,
      ),
      store: sttStore,
      inbox: inbox,
      chain: sttChain,
      transcribe: (
          {required model, required audioPath, required language}) async {
        onTranscribe();
        return 'Hä? Was hast du gesagt?';
      },
    );

    // Always-trouble dispatcher: every completed cycle would auto-trigger an
    // NUI bundle if the cycle were ever allowed to run.
    final dispatcher = ComprehensionDispatcher(
      // Quotes the transcript back at itself, so this stays an
      // ALWAYS-trouble fake under the evidence gate
      // rather than silently
      // becoming an always-CLEAR one and making the test vacuous.
      llmClassify: (transcript) async =>
          (trouble: true, latencyMs: 1, evidence: transcript),
    );

    // Only used for its warm-up lifecycle — the injected llmTextCall makes
    // warmUp() short-circuit before the model store is ever consulted (same
    // reasoning as EngineDrivenPipeline.build's own gemma wiring).
    final gemma = GemmaClassifier(
      spec: defaultLlmModel,
      store: LlmModelStore(
        supportDirResolver: () async => tmpRoot,
        downloadBytes: (_) async => throw 'audit: no network allowed',
        loadAsset: (_) async => throw 'audit: no assets in test',
      ),
      llmTextCall: (_) async => 'TROUBLE',
    );

    final store = AnalysisStore(
      backend: _FfiStoreBackend(),
      keyProvider: () async => 'flag-review-privacy-key',
      path: '${tmpRoot.path}/analysis.db',
    );
    await store.open();
    final analysis =
        AnalysisService(store: store, model: DifficultyModel.seeded(7));

    final nuiWriter =
        NuiWriter(supportDirResolver: () async => tmpRoot);

    final engine = DetectionEngine(
      permission: MicPermission(
        checker: () async => PermissionStatus.granted,
        requester: () async => PermissionStatus.granted,
      ),
      capture: CaptureService(api: _NoopForegroundTaskApi()),
      sttInbox: inbox,
      recorder: _NoisyRingBufferRecorder(),
      stt: stt,
      gemma: gemma,
      dispatcher: dispatcher,
      // One chain for the inbox, whisper AND the engine (see [DetectionEngine]).
      sttChain: sttChain,
      analysis: analysis,
      ownsAnalysis: true,
      settings: const AppSettings(
        rollingWindowSeconds: 60,
        retrospectWindowSeconds: 1,
        nuiPersistenceEnabled: true,
      ),
      nuiWriter: nuiWriter,
      cycleInterval: cycleInterval,
    );

    return _CycleGatedEngineHarness._(engine: engine, tmpRoot: tmpRoot);
  }
}
