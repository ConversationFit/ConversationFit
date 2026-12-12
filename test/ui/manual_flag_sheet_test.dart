import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:whisper_ggml/whisper_ggml.dart';

import 'package:conversationfit/detection_engine.dart';
import 'package:conversationfit/features/audio_capture/audio_buffer.dart';
import 'package:conversationfit/features/audio_capture/capture_service.dart';
import 'package:conversationfit/features/audio_capture/mic_permission.dart';
import 'package:conversationfit/features/audio_capture/mic_recorder.dart';
import 'package:conversationfit/features/audio_capture/ring_buffer.dart';
import 'package:conversationfit/features/comprehension/comprehension_dispatcher.dart';
import 'package:conversationfit/features/comprehension/gemma_classifier.dart';
import 'package:conversationfit/features/comprehension/llm_model_config.dart';
import 'package:conversationfit/features/comprehension/llm_model_store.dart';
import 'package:conversationfit/features/nuis/buffer_replay_player.dart';
import 'package:conversationfit/features/nuis/nui_severity.dart';
import 'package:conversationfit/features/nuis/nui_writer.dart';
import 'package:conversationfit/features/nuis/snippet_encoder.dart';
import 'package:conversationfit/features/nuis/transcript_log.dart';
import 'package:conversationfit/features/settings/app_settings.dart';
import 'package:conversationfit/features/stt/stt_config.dart';
import 'package:conversationfit/features/stt/stt_inbox.dart';
import 'package:conversationfit/features/stt/stt_model_store.dart';
import 'package:conversationfit/features/stt/stt_serial.dart';
import 'package:conversationfit/features/stt/whisper_stt_engine.dart';
import 'package:conversationfit/ui/manual_flag_sheet.dart';

/// Same fake as test/detection_engine_test.dart's `_FakeCaptureApi` — keeps
/// `DetectionEngine.start()`'s foreground-service call off the real plugin
/// channel.
class _FakeCaptureApi implements ForegroundTaskApi {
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
  }) async =>
      ServiceRequestSuccess();

  @override
  Future<ServiceRequestResult> stopService() async => ServiceRequestSuccess();

  @override
  Future<bool> isRunningService() async => true;
}

/// A [RecordingSource] + [SpanReadableSource] backed by a real [RingBuffer]
/// — same fake as test/detection_engine_test.dart's `_BufferBackedRecorder`,
/// duplicated here per this repo's test convention (each widget-test file
/// keeps its own copy of the fakes it needs). Its `readSpan` returns a span
/// whose sample count and covered duration stay internally consistent — the
/// review session's `previewAt` math needs that, unlike a canned `SpanRead`.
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
        samples: const [],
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

/// Builds a [_BufferBackedRecorder] with [fillSeconds] of ramp PCM already
/// pushed at [sampleRateHz] into a [windowSeconds]-wide buffer — so a frozen
/// snapshot's covered length is exactly [fillSeconds]. Mirrors
/// test/detection_engine_test.dart's `_bufferRecorder`.
_BufferBackedRecorder _bufferRecorder({
  int sampleRateHz = 1000,
  int windowSeconds = 60,
  int fillSeconds = 40,
}) {
  final buffer = RingBuffer(
      windowSize: Duration(seconds: windowSeconds), sampleRateHz: sampleRateHz);
  if (fillSeconds > 0) {
    buffer.push(
        List<int>.generate(sampleRateHz * fillSeconds, (i) => 1 + (i % 100)));
  }
  return _BufferBackedRecorder(buffer);
}

/// Spy [NuiWriter] (mirrors test/detection_engine_test.dart's
/// `_SpyNuiWriter`): records the manual-flag `capture()` call instead
/// of touching disk.
class _SpyNuiWriter extends NuiWriter {
  /// The decision record the engine handed the writer, so a test can assert
  /// that an auto-trigger carries its source/latency/evidence and a manual
  /// flag carries none.
  NuiDecision? lastDecision;

  int captureCalls = 0;
  NuiTrigger? lastTrigger;
  SpanRead? lastSpan;
  DateTime? lastPointOfTime;
  NuiBundleResult result = const NuiBundleResult(
    bundleName: '21000102T030000Z-manualflag',
    bundleDirPath: '/fake/incidents/21000102T030000Z-manualflag',
    audioFormat: EncodeResult.formatWav,
  );

  DateTime? lastMarkedStart;
  DateTime? lastMarkedEnd;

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
    captureCalls++;
    lastTrigger = trigger;
    lastSpan = span;
    lastPointOfTime = pointOfTime;
    lastMarkedStart = markedStart;
    lastMarkedEnd = markedEnd;
    return result;
  }

  @override
  Future<List<String>> enforceRetention({
    int cap = 50,
    String? keepBundle,
  }) async =>
      const [];
}

/// Builds a real (not-yet-started) [DetectionEngine] wired entirely with
/// fakes — no AnalysisService (these tests exercise the bundle-capture half
/// of the review session, not event persistence). Same technique as
/// test/ui/production_screen_test.dart's `_buildFakeEngine`; callers
/// `.start()` it themselves inside `tester.runAsync` (see [pumpSheet] below
/// — `.start()` does real `dart:io` staging-file checks that need the real
/// event loop).
DetectionEngine _buildEngine(
  Directory tmpDir, {
  required RecordingSource recorder,
  NuiWriter? nuiWriter,
  AppSettings settings = const AppSettings(nuiPersistenceEnabled: true),
}) {
  final permission = MicPermission(
    checker: () async => PermissionStatus.granted,
    requester: () async => PermissionStatus.granted,
  );
  final capture = CaptureService(api: _FakeCaptureApi());

  final modelDir = Directory('${tmpDir.path}/models')..createSync();
  File('${modelDir.path}/ggml-tiny.bin').writeAsBytesSync(const [0]);
  File('${modelDir.path}/ggml-tiny.bin.variant')
      .writeAsStringSync(SttQuantization.q5_1.fileSuffix);
  File('${modelDir.path}/${defaultLlmModel.fileName}')
      .writeAsBytesSync(const [0]);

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
        'stub transcript',
  );
  final llmStore = LlmModelStore(
    supportDirResolver: () async => modelDir,
    downloadBytes: (_) async => throw 'no network in test',
    loadAsset: (_) async => throw 'no assets in test',
  );
  final gemma = GemmaClassifier(
    spec: defaultLlmModel,
    store: llmStore,
    llmTextCall: (prompt) async => 'TROUBLE',
  );
  final dispatcher = ComprehensionDispatcher(
    llmClassify: buildLlmClassifyCall(gemma.classifyRaw),
  );
  return DetectionEngine(
    permission: permission,
    capture: capture,
    sttInbox: inbox,
    recorder: recorder,
    stt: stt,
    gemma: gemma,
    dispatcher: dispatcher,
    // One chain for the inbox, whisper AND the engine (see [DetectionEngine]).
    sttChain: sttChain,
    settings: settings,
    nuiWriter: nuiWriter,
  );
}

/// A stub whose pause can hold or fail, so a test reaches the save's
/// waiting and failure paths.
class _HoldingPlayer extends StubBufferReplayPlayer {
  Completer<void>? hold;
  Object? failWith;

  @override
  Future<void> pause() async {
    final h = hold;
    if (h != null) await h.future;
    final f = failWith;
    if (f != null) {
      failWith = null;
      throw f;
    }
    await super.pause();
  }
}

void main() {
  late Directory tmpDir;

  setUp(() {
    tmpDir = Directory.systemTemp.createTempSync('manual_flag_sheet_test_');
  });

  tearDown(() {
    if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
  });

  /// Starts [engine] for real (`.start()` does real `dart:io` staging-file
  /// checks even against pre-staged fakes) inside `tester.runAsync` — the
  /// test body otherwise runs in `flutter_test`'s FakeAsync zone, where a
  /// real `dart:io` await never resolves without it (same convention as
  /// test/ui/production_screen_test.dart's `settle`/`tapAndSettle`) — then
  /// pumps the sheet open from a bare button.
  Future<void> pumpSheet(
    WidgetTester tester,
    DetectionEngine engine, {
    required BufferReplayPlayer Function() playerFactory,
  }) async {
    await tester.runAsync(engine.start);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => ElevatedButton(
            onPressed: () => showManualFlagSheet(context, engine,
                playerFactory: playerFactory),
            child: const Text('open'),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
  }

  // The sheet scrolls, so its actions stay
  // reachable in landscape at a large text size.
  testWidgets('the actions are reachable in landscape at large text',
      (tester) async {
    tester.view.physicalSize = const Size(800, 360);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final engine = _buildEngine(
      tmpDir,
      recorder: _bufferRecorder(fillSeconds: 40),
      settings: const AppSettings(
          nuiPersistenceEnabled: true,
          rollingWindowSeconds: 60, retrospectWindowSeconds: 10),
    );
    final stub = StubBufferReplayPlayer();
    await tester.runAsync(engine.start);
    await tester.pumpWidget(MaterialApp(
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: const TextScaler.linear(2.0)),
        child: child!,
      ),
      home: Scaffold(
        body: Builder(
          builder: (context) => ElevatedButton(
            onPressed: () => showManualFlagSheet(context, engine,
                playerFactory: () => stub),
            child: const Text('open'),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    final confirm = find.byKey(const Key('flag-confirm'));
    await tester.ensureVisible(confirm);
    await tester.pumpAndSettle();
    final rect = tester.getRect(confirm);
    expect(rect.bottom, lessThanOrEqualTo(360));
    expect(rect.top, greaterThanOrEqualTo(0));
    expect(confirm.hitTestable(), findsOneWidget);
  });

  testWidgets(
      'opens with the review copy and the scrubber at the snapshot end',
      (tester) async {
    final recorder = _bufferRecorder(fillSeconds: 40);
    final engine = _buildEngine(
      tmpDir,
      recorder: recorder,
      settings: const AppSettings(
          nuiPersistenceEnabled: true,
          rollingWindowSeconds: 60, retrospectWindowSeconds: 10),
    );
    final stub = StubBufferReplayPlayer();

    await pumpSheet(tester, engine, playerFactory: () => stub);

    expect(find.text('Flag an NUI'), findsOneWidget);
    expect(find.byKey(const Key('flag-review-copy')), findsOneWidget);

    final slider =
        tester.widget<Slider>(find.byKey(const Key('flag-review-scrubber')));
    expect(slider.max, 40000);
    expect(slider.value, slider.max);

    final load = stub.calls.whereType<LoadCall>().single;
    expect(load.sampleRateHz, 1000);
    expect(load.samples, hasLength(40 * 1000));
  });

  testWidgets(
      'preview shows the full retrospect window unclamped at the end, and '
      'a clamp warning once scrubbed near the start', (tester) async {
    final recorder = _bufferRecorder(fillSeconds: 40);
    final engine = _buildEngine(
      tmpDir,
      recorder: recorder,
      settings: const AppSettings(
          nuiPersistenceEnabled: true,
          rollingWindowSeconds: 60, retrospectWindowSeconds: 10),
    );
    final stub = StubBufferReplayPlayer();

    await pumpSheet(tester, engine, playerFactory: () => stub);

    final atEnd =
        tester.widget<Text>(find.byKey(const Key('flag-span-preview'))).data;
    expect(atEnd, 'Will save 0:10 ending here');

    final sliderRect =
        tester.getRect(find.byKey(const Key('flag-review-scrubber')));
    await tester.tapAt(sliderRect.centerLeft + const Offset(2, 0));
    await tester.pump();

    final atStart =
        tester.widget<Text>(find.byKey(const Key('flag-span-preview'))).data;
    expect(atStart, contains('only'));
    expect(atStart, contains('of audio available before this point'));
  });

  testWidgets('nudge buttons seek ±5 s, clamped to the snapshot bounds',
      (tester) async {
    final recorder = _bufferRecorder(fillSeconds: 40);
    final engine = _buildEngine(
      tmpDir,
      recorder: recorder,
      settings: const AppSettings(
          nuiPersistenceEnabled: true,
          rollingWindowSeconds: 60, retrospectWindowSeconds: 10),
    );
    final stub = StubBufferReplayPlayer();

    await pumpSheet(tester, engine, playerFactory: () => stub);

    // Starts at the snapshot end (40 s). Back 5 s twice -> 30 s.
    await tester.tap(find.byKey(const Key('flag-review-back5')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('flag-review-back5')));
    await tester.pump();

    expect(stub.calls.whereType<SeekCall>().last.position,
        const Duration(seconds: 30));
    expect(
        tester.widget<Slider>(find.byKey(const Key('flag-review-scrubber'))).value,
        30000);

    // Forward 5 s x 3 from 30 s clamps at the 40 s snapshot end, not 45 s.
    for (var i = 0; i < 3; i++) {
      await tester.tap(find.byKey(const Key('flag-review-fwd5')));
      await tester.pump();
    }

    expect(stub.calls.whereType<SeekCall>().last.position,
        const Duration(seconds: 40));

    // Nudging back past zero clamps at zero, not negative.
    for (var i = 0; i < 10; i++) {
      await tester.tap(find.byKey(const Key('flag-review-back5')));
      await tester.pump();
    }
    expect(stub.calls.whereType<SeekCall>().last.position, Duration.zero);
  });

  testWidgets(
      'REGRESSION: a stray positionStream event before playback starts '
      'does not clobber the snapshot-end default mark', (tester) async {
    final recorder = _bufferRecorder(fillSeconds: 40);
    final engine = _buildEngine(
      tmpDir,
      recorder: recorder,
      settings: const AppSettings(
          nuiPersistenceEnabled: true,
          rollingWindowSeconds: 60, retrospectWindowSeconds: 10),
    );
    final stub = StubBufferReplayPlayer();

    await pumpSheet(tester, engine, playerFactory: () => stub);

    // The real just_audio player emits an early 0:00 position update right
    // after `load()`, before this widget's own post-load seek takes effect
    // — device-observed to clobber the snapshot-end default down to 0:00
    // when applied unconditionally.
    stub.positionController.add(Duration.zero);
    await tester.pump();
    await tester.pump();

    expect(
        tester.widget<Slider>(find.byKey(const Key('flag-review-scrubber'))).value,
        40000);
    expect(
        tester.widget<Text>(find.byKey(const Key('flag-span-preview'))).data,
        'Will save 0:10 ending here');
  });

  testWidgets(
      'positionStream emissions move the mark only while playing; pausing '
      'stops tracking further emissions', (tester) async {
    final recorder = _bufferRecorder(fillSeconds: 40);
    final engine = _buildEngine(
      tmpDir,
      recorder: recorder,
      settings: const AppSettings(
          nuiPersistenceEnabled: true,
          rollingWindowSeconds: 60, retrospectWindowSeconds: 10),
    );
    final stub = StubBufferReplayPlayer();

    await pumpSheet(tester, engine, playerFactory: () => stub);

    await tester.tap(find.byKey(const Key('flag-review-play')));
    await tester.pumpAndSettle();

    stub.positionController.add(const Duration(seconds: 12));
    await tester.pump();
    await tester.pump();

    expect(
        tester.widget<Slider>(find.byKey(const Key('flag-review-scrubber'))).value,
        12000);

    // Pause: further emissions must not move the mark anymore.
    await tester.tap(find.byKey(const Key('flag-review-play')));
    await tester.pumpAndSettle();

    stub.positionController.add(const Duration(seconds: 30));
    await tester.pump();
    await tester.pump();

    expect(
        tester.widget<Slider>(find.byKey(const Key('flag-review-scrubber'))).value,
        12000);
  });

  testWidgets(
      'starting playback with the mark at the snapshot end seeks to the '
      'start first (full listen-through), not to the mark itself',
      (tester) async {
    final recorder = _bufferRecorder(fillSeconds: 40);
    final engine = _buildEngine(
      tmpDir,
      recorder: recorder,
      settings: const AppSettings(
          nuiPersistenceEnabled: true,
          rollingWindowSeconds: 60, retrospectWindowSeconds: 10),
    );
    final stub = StubBufferReplayPlayer();

    await pumpSheet(tester, engine, playerFactory: () => stub);

    await tester.tap(find.byKey(const Key('flag-review-play')));
    await tester.pumpAndSettle();

    expect(stub.calls.whereType<SeekCall>().last.position, Duration.zero);
    final seekIdx = stub.calls.lastIndexWhere((c) => c is SeekCall);
    final playIdx = stub.calls.indexWhere((c) => c is PlayCall);
    expect(playIdx, greaterThan(seekIdx));
  });

  testWidgets(
      'starting playback with the mark clear of the snapshot end seeks to '
      'the mark itself before playing', (tester) async {
    final recorder = _bufferRecorder(fillSeconds: 40);
    final engine = _buildEngine(
      tmpDir,
      recorder: recorder,
      settings: const AppSettings(
          nuiPersistenceEnabled: true,
          rollingWindowSeconds: 60, retrospectWindowSeconds: 10),
    );
    final stub = StubBufferReplayPlayer();

    await pumpSheet(tester, engine, playerFactory: () => stub);

    // Move the mark well clear of the "near end" zone (40 s -> 20 s: four
    // back5 nudges; one nudge alone (35 s) is still within the "near end"
    // threshold and would seek to zero instead).
    for (var i = 0; i < 4; i++) {
      await tester.tap(find.byKey(const Key('flag-review-back5')));
      await tester.pump();
    }

    await tester.tap(find.byKey(const Key('flag-review-play')));
    await tester.pumpAndSettle();

    expect(stub.calls.whereType<SeekCall>().last.position,
        const Duration(seconds: 20));
    final seekIdx = stub.calls.lastIndexWhere((c) => c is SeekCall);
    final playIdx = stub.calls.indexWhere((c) => c is PlayCall);
    expect(playIdx, greaterThan(seekIdx));
  });

  testWidgets(
      'reaching the snapshot end during playback self-pauses, flipping '
      'the play button back to the play icon', (tester) async {
    final recorder = _bufferRecorder(fillSeconds: 40);
    final engine = _buildEngine(
      tmpDir,
      recorder: recorder,
      settings: const AppSettings(
          nuiPersistenceEnabled: true,
          rollingWindowSeconds: 60, retrospectWindowSeconds: 10),
    );
    final stub = StubBufferReplayPlayer();

    await pumpSheet(tester, engine, playerFactory: () => stub);

    // Move the mark clear of the "near end" zone (40 s -> 30 s) so playback
    // resumes from the mark itself rather than jumping to zero.
    await tester.tap(find.byKey(const Key('flag-review-back5')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('flag-review-back5')));
    await tester.pump();

    await tester.tap(find.byKey(const Key('flag-review-play')));
    await tester.pumpAndSettle();
    expect(stub.calls.whereType<SeekCall>().last.position,
        const Duration(seconds: 30));
    expect(
        tester.widget<Icon>(find.descendant(
            of: find.byKey(const Key('flag-review-play')),
            matching: find.byType(Icon))).icon,
        Icons.pause);

    // Simulate the stream reaching the snapshot end.
    stub.positionController.add(const Duration(seconds: 40));
    await tester.pump();
    await tester.pump();

    expect(
        tester.widget<Icon>(find.descendant(
            of: find.byKey(const Key('flag-review-play')),
            matching: find.byType(Icon))).icon,
        Icons.play_arrow);
    expect(
        tester.widget<Slider>(find.byKey(const Key('flag-review-scrubber'))).value,
        40000);
  });

  testWidgets(
      'the confirm button disables at a mark with zero covered audio, and '
      're-enables away from it', (tester) async {
    final recorder = _bufferRecorder(fillSeconds: 40);
    final engine = _buildEngine(
      tmpDir,
      recorder: recorder,
      settings: const AppSettings(
          nuiPersistenceEnabled: true,
          rollingWindowSeconds: 60, retrospectWindowSeconds: 10),
    );
    final stub = StubBufferReplayPlayer();

    await pumpSheet(tester, engine, playerFactory: () => stub);

    // At the default (snapshot end) position, plenty is covered.
    expect(
        tester
            .widget<FilledButton>(find.byKey(const Key('flag-confirm')))
            .onPressed,
        isNotNull);

    // Nudge back until clamped at exactly zero (40 s / 5 s step -> 8 taps,
    // one extra to prove it stays clamped there).
    for (var i = 0; i < 9; i++) {
      await tester.tap(find.byKey(const Key('flag-review-back5')));
      await tester.pump();
    }
    expect(
        tester.widget<Slider>(find.byKey(const Key('flag-review-scrubber'))).value,
        0.0);
    expect(
        tester
            .widget<FilledButton>(find.byKey(const Key('flag-confirm')))
            .onPressed,
        isNull);

    // Moving away from zero covers some audio again — re-enabled.
    await tester.tap(find.byKey(const Key('flag-review-fwd5')));
    await tester.pump();
    expect(
        tester
            .widget<FilledButton>(find.byKey(const Key('flag-confirm')))
            .onPressed,
        isNotNull);
  });

  testWidgets(
      'confirm calls confirmAt at the scrubbed position, closes the '
      'session, disposes the player, and shows the recording-saved '
      'SnackBar', (tester) async {
    final recorder = _bufferRecorder(fillSeconds: 40);
    final spyWriter = _SpyNuiWriter();
    final engine = _buildEngine(
      tmpDir,
      recorder: recorder,
      nuiWriter: spyWriter,
      settings: const AppSettings(
          nuiPersistenceEnabled: true,
          rollingWindowSeconds: 60, retrospectWindowSeconds: 10),
    );
    final stub = StubBufferReplayPlayer();

    await pumpSheet(tester, engine, playerFactory: () => stub);

    // Scrub back 5 s (40 s -> 35 s) before confirming.
    await tester.tap(find.byKey(const Key('flag-review-back5')));
    await tester.pump();

    await tester.tap(find.byKey(const Key('flag-confirm')));
    await tester.pumpAndSettle();

    expect(spyWriter.captureCalls, 1);
    expect(spyWriter.lastTrigger, NuiTrigger.manualflag);
    // The retrospect window (10 s) is unclamped 35 s into a 40 s snapshot.
    expect(spyWriter.lastSpan!.coveredLength, const Duration(seconds: 10));
    expect(spyWriter.lastSpan!.clamped, isFalse);
    expect(find.text('NUI flagged, recording saved'), findsOneWidget);
    expect(stub.disposed, isTrue);

    // The session actually closed — a fresh review can be opened again (a
    // still-open session would make beginFlagReview throw instead).
    final reopened = engine.beginFlagReview();
    expect(reopened, isNotNull);
    await reopened!.close();
  });

  testWidgets(
      'cancel closes the session without confirming, and disposes the '
      'player', (tester) async {
    final recorder = _bufferRecorder(fillSeconds: 40);
    final spyWriter = _SpyNuiWriter();
    final engine = _buildEngine(
      tmpDir,
      recorder: recorder,
      nuiWriter: spyWriter,
      settings: const AppSettings(
          nuiPersistenceEnabled: true,
          rollingWindowSeconds: 60, retrospectWindowSeconds: 10),
    );
    final stub = StubBufferReplayPlayer();

    await pumpSheet(tester, engine, playerFactory: () => stub);

    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    expect(spyWriter.captureCalls, 0);
    expect(stub.disposed, isTrue);

    final reopened = engine.beginFlagReview();
    expect(reopened, isNotNull);
    await reopened!.close();
  });

  testWidgets(
      'dismissing the sheet via the modal barrier also closes the session '
      'and disposes the player', (tester) async {
    final recorder = _bufferRecorder(fillSeconds: 40);
    final engine = _buildEngine(
      tmpDir,
      recorder: recorder,
      settings: const AppSettings(
          nuiPersistenceEnabled: true,
          rollingWindowSeconds: 60, retrospectWindowSeconds: 10),
    );
    final stub = StubBufferReplayPlayer();

    await pumpSheet(tester, engine, playerFactory: () => stub);

    // Tap the modal barrier (top-left corner, outside the sheet) to
    // dismiss without going through Cancel or Confirm.
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();

    expect(find.text('Flag an NUI'), findsNothing);
    expect(stub.disposed, isTrue);

    final reopened = engine.beginFlagReview();
    expect(reopened, isNotNull);
    await reopened!.close();
  });

  testWidgets(
      'persistence disabled: sheet notes no audio will be stored, and '
      'confirm shows the plain flagged SnackBar', (tester) async {
    final recorder = _bufferRecorder(fillSeconds: 40);
    final spyWriter = _SpyNuiWriter();
    final engine = _buildEngine(
      tmpDir,
      recorder: recorder,
      nuiWriter: spyWriter,
      settings: const AppSettings(
        rollingWindowSeconds: 60,
        retrospectWindowSeconds: 10,
        nuiPersistenceEnabled: false,
      ),
    );
    final stub = StubBufferReplayPlayer();

    await pumpSheet(tester, engine, playerFactory: () => stub);
    expect(
        find.byKey(const Key('flag-persistence-off-note')), findsOneWidget);

    await tester.tap(find.byKey(const Key('flag-confirm')));
    await tester.pumpAndSettle();

    expect(spyWriter.captureCalls, 0);
    expect(find.text('NUI counted in Insights, recording not saved'),
        findsOneWidget);
    expect(find.text('NUI flagged, recording saved'), findsNothing);
  });

  testWidgets(
      "shows 'Turn on recording first.' and never opens the sheet when the "
      'engine is not running', (tester) async {
    final engine = _buildEngine(tmpDir, recorder: _bufferRecorder());

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => ElevatedButton(
            onPressed: () => showManualFlagSheet(context, engine,
                playerFactory: () => StubBufferReplayPlayer()),
            child: const Text('open'),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(find.text('Turn on recording first.'), findsOneWidget);
    expect(find.text('Flag an NUI'), findsNothing);
  });

  // A save in progress is shown, and a failed save
  // closes the review and says so.
  testWidgets('a confirmed flag shows Saving until it is stored',
      (tester) async {
    final engine = _buildEngine(tmpDir,
        recorder: _bufferRecorder(fillSeconds: 40),
        nuiWriter: _SpyNuiWriter(),
        settings: const AppSettings(
            nuiPersistenceEnabled: true,
            rollingWindowSeconds: 60, retrospectWindowSeconds: 10));
    final player = _HoldingPlayer();
    await pumpSheet(tester, engine, playerFactory: () => player);

    player.hold = Completer<void>();
    await tester.tap(find.byKey(const Key('flag-confirm')));
    await tester.pump();
    expect(find.byKey(const Key('flag-saving')), findsOneWidget);
    expect(find.text('Saving…'), findsOneWidget);

    player.hold!.complete();
    player.hold = null;
    await tester.pumpAndSettle();
    expect(find.text('Saving…'), findsNothing);
    expect(find.text('NUI flagged, recording saved'), findsOneWidget);
  });

  testWidgets('a failed save closes the review and says so', (tester) async {
    final spyWriter = _SpyNuiWriter();
    final engine = _buildEngine(tmpDir,
        recorder: _bufferRecorder(fillSeconds: 40),
        nuiWriter: spyWriter,
        settings: const AppSettings(
            nuiPersistenceEnabled: true,
            rollingWindowSeconds: 60, retrospectWindowSeconds: 10));
    final player = _HoldingPlayer();
    await pumpSheet(tester, engine, playerFactory: () => player);

    player.failWith = StateError('disk');
    await tester.tap(find.byKey(const Key('flag-confirm')));
    await tester.pumpAndSettle();

    expect(find.text('Flag an NUI'), findsNothing);
    expect(find.text('Could not save this flag. Tap Flag NUI to try again.'),
        findsOneWidget);
    expect(spyWriter.captureCalls, 0);
    expect(player.disposed, isTrue);
    // The session is closed, so cycles resume and a new review opens.
    final reopened = engine.beginFlagReview();
    expect(reopened, isNotNull);
    await reopened!.close();
  });

  testWidgets('the scrubber is named and read in m:ss', (tester) async {
    final handle = tester.ensureSemantics();
    final engine = _buildEngine(tmpDir,
        recorder: _bufferRecorder(fillSeconds: 40),
        settings: const AppSettings(
            nuiPersistenceEnabled: true,
            rollingWindowSeconds: 60, retrospectWindowSeconds: 10));
    await pumpSheet(tester, engine,
        playerFactory: () => StubBufferReplayPlayer());
    // What a screen reader gets: the merged node.
    final data = tester
        .getSemantics(find.byKey(const Key('flag-review-scrubber')))
        .getSemanticsData();
    expect(data.label, 'Flag position');
    expect(data.value, '0:40 of 0:40');
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    handle.dispose();
  });
}
