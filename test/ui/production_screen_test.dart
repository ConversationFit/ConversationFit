import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_gemma/flutter_gemma.dart' show InferenceModel;
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:whisper_ggml/whisper_ggml.dart';

import 'package:conversationfit/detection_engine.dart';
import 'package:conversationfit/features/analysis/analysis_service.dart';
import 'package:conversationfit/features/audio_capture/audio_buffer.dart';
import 'package:conversationfit/features/audio_capture/capture_service.dart';
import 'package:conversationfit/features/audio_capture/mic_permission.dart';
import 'package:conversationfit/features/audio_capture/mic_recorder.dart';
import 'package:conversationfit/features/audio_capture/mic_route.dart';
import 'package:conversationfit/features/audio_capture/mic_router.dart';
import 'package:conversationfit/features/audio_capture/ring_buffer.dart';
import 'package:conversationfit/features/battery/battery_reader.dart';
import 'package:conversationfit/features/comprehension/comprehension_dispatcher.dart';
import 'package:conversationfit/features/comprehension/gemma_classifier.dart';
import 'package:conversationfit/features/comprehension/llm_model_config.dart';
import 'package:conversationfit/features/comprehension/llm_model_store.dart';
import 'package:conversationfit/features/nuis/buffer_replay_player.dart';
import 'package:conversationfit/features/nuis/nui_reader.dart';
import 'package:conversationfit/features/nuis/nui_transcription_service.dart';
import 'package:conversationfit/features/nuis/nui_writer.dart';
import 'package:conversationfit/features/nuis/pending_review_runner.dart';
import 'package:conversationfit/features/nuis/snippet_encoder.dart';
import 'package:conversationfit/features/learning/difficulty_model.dart';
import 'package:conversationfit/features/settings/app_settings.dart';
import 'package:conversationfit/features/settings/settings_service.dart';
import 'package:conversationfit/features/storage/analysis_store.dart';
import 'package:conversationfit/features/stt/stt_config.dart';
import 'package:conversationfit/features/stt/stt_inbox.dart';
import 'package:conversationfit/features/stt/stt_model_store.dart';
import 'package:conversationfit/features/stt/stt_serial.dart';
import 'package:conversationfit/features/stt/whisper_stt_engine.dart';
import 'package:conversationfit/main.dart';
import '../features/audio_capture/mic_router_test.dart'
    show FakeMicRouteChannel;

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

/// Fake [RecordingSource] — never touches the real `record` plugin, so the
/// running-state tests below need no method-channel mock. Also implements
/// [SpanReadableSource] (a fixed short span of silence) so
/// `DetectionEngine.beginFlagReview` has something to freeze — the flag
/// sheet's opening test below needs a non-null session.
/// A microphone that dies after its first start and never comes back, so
/// the engine's one restart fails and capture stops with an error.
class _DyingRecorder extends _NoopRecorder {
  @override
  bool get isRecording => false;
}

class _NoopRecorder implements RecordingSource, SpanReadableSource {
  bool _started = false;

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
  }) {
    final samples = List<int>.filled(1000, 0);
    return SpanRead(
      samples: samples,
      sampleRateHz: micSampleRateHz,
      requestedOffset: offsetFromNewest,
      requestedLength: length,
      coveredOffset: offsetFromNewest,
      coveredLength:
          Duration(milliseconds: (samples.length * 1000) ~/ micSampleRateHz),
      clamped: true,
    );
  }
}

/// A [_NoopRecorder] whose stream can die under a running engine, and which
/// cannot be brought back. Drives the one
/// thing only a widget test can show: that an unrecoverable mic loss reaches
/// the operator instead of leaving the switch on over a deaf app.
class _DeadStreamRecorder extends _NoopRecorder {
  int startCount = 0;

  void killStream() => _started = false;

  @override
  Future<void> start() async {
    startCount++;
    if (startCount == 1) {
      _started = true;
      return;
    }
    throw StateError('mic unavailable, held elsewhere');
  }
}

/// A [_NoopRecorder] whose first window read parks on [parked]: the cycle that made it stays in flight,
/// so a stop pressed meanwhile has a final phase to wait through. Every later
/// read, the stop's own tail copy included, answers at once with silence too
/// short to judge, so the in-flight cycle is the only work stop waits for.
class _ParkedReadRecorder extends _NoopRecorder {
  final Completer<AudioSnippet> parked = Completer<AudioSnippet>();
  bool parkedRead = false;

  @override
  Future<AudioSnippet> latestSnippet({Duration? length}) {
    if (parkedRead) return super.latestSnippet(length: length);
    parkedRead = true;
    return parked.future;
  }

  void release() => parked.complete(AudioSnippet(
        samples: const [],
        sampleRateHz: micSampleRateHz,
        capturedAt: DateTime.now(),
      ));
}

/// A [_NoopRecorder] whose stop waits on [release], so a test can look at the
/// screen while stop runs.
class _SlowStopRecorder extends _NoopRecorder {
  final Completer<void> release = Completer<void>();

  @override
  Future<void> stop() async {
    await release.future;
    await super.stop();
  }
}

/// Same fake backend as test/ui/ui_test.dart — sqflite-FFI in place of the
/// platform SQLCipher plugin.
class _FfiBackend implements StoreBackend {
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
          version: version, onCreate: onCreate, onUpgrade: onUpgrade),
    );
  }
}

/// Fake [NuiReader]: only
/// [listNuis] and [readNui] are public outside the library, so a
/// [PendingReviewRunner] test seam needs no filesystem plumbing. Every
/// bundle in [pendingNames] reports a provisional transcript.
class _FakeNuiReader implements NuiReader {
  final List<String> pendingNames;
  _FakeNuiReader(this.pendingNames);

  @override
  Future<List<NuiSummary>> listNuis() async => [
        for (final name in pendingNames)
          NuiSummary(
            bundleName: name,
            timestamp: DateTime.utc(2026, 1, 15),
            trigger: NuiTrigger.autodetected,
          ),
      ];

  @override
  Future<NuiDetail> readNui(String bundleName) async => NuiDetail(
        bundleName: bundleName,
        audioPath: '/tmp/$bundleName/audio.wav',
        audioFormat: EncodeResult.formatWav,
        transcriptText: '(provisional)',
        transcriptIsProvisional: true,
        snapshot: const {},
      );
}

/// Fake [NuiTranscriptionService] that just records every bundle name it
/// was asked to transcribe: the review-runner trigger tests only need to observe that
/// stopping capture did or did not start a pass, not how a pass decodes.
class _RecordingTranscriptionService implements NuiTranscriptionService {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

  @override
  Future<String> transcribeCycle({
    required String cycleDirPath,
    required String audioPath,
    required String audioFormat,
    int? threads,
  }) =>
      throw UnimplementedError();

  final List<String> calls = [];

  @override
  Future<String> transcribeBundle(String bundleName, {int? threads}) async {
    calls.add(bundleName);
    return 'ok';
  }
}

/// A bundle name stamped far in the future: the shell now bounds the pass to
/// bundles stamped at or after the real instant capture started, and a
/// wall-clock instant is what these tests get, so a fixture bundle has to
/// outlast it.
const _inSessionBundle = '29991231T235959Z-autodetected';

/// [PendingReviewRunner] that records the `since` the shell handed it
/// and then runs the real
/// pass, so the same test can observe both the bound and its effect.
class _RecordingRunner extends PendingReviewRunner {
  _RecordingRunner({required super.reader, required super.service});

  bool called = false;
  DateTime? since;

  @override
  Future<void> runPending({DateTime? since}) {
    called = true;
    this.since = since;
    return super.runPending(since: since);
  }
}

/// Builds a real [DetectionEngine] wired entirely with fakes/stubs — same
/// technique as test/detection_engine_test.dart's `_buildEngine` — so
/// `.start()` succeeds immediately without whisper_ggml, Gemma, or the
/// `record` plugin. Used as the `engineFactory` test seam to
/// drive the production screen into its running state.
DetectionEngine _buildFakeEngine(
  Directory tmpDir, {
  RecordingSource? recorder,
  // Battery reader seam.
  // Omitted means no reader, so no cycle takes a reading.
  BatteryReader? battery,
  Duration? cycleInterval,
  AppSettings settings = const AppSettings(nuiPersistenceEnabled: true),
  PermissionStatus micStatus = PermissionStatus.granted,
  // Replaces the injected text call with a real load through this loader,
  // for the start paths where the model does not load.
  LlmModelLoader? llmLoader,
  Duration llmLoadTimeout = const Duration(milliseconds: 100),
  // Leaves the text model unstaged and downloads it through this seam.
  Future<void> Function(Uri url, File target, void Function(int, int?) onProgress)?
      llmDownload,
}) {
  final permission = MicPermission(
    checker: () async => micStatus,
    requester: () async => micStatus,
  );
  final capture = CaptureService(api: _FakeCaptureApi());

  final modelDir = Directory('${tmpDir.path}/models')..createSync();
  File('${modelDir.path}/ggml-tiny.bin').writeAsBytesSync(const [0]);
  File('${modelDir.path}/ggml-tiny.bin.variant')
      .writeAsStringSync(SttQuantization.q5_1.fileSuffix);
  if (llmDownload == null) {
    File('${modelDir.path}/${defaultLlmModel.fileName}')
        .writeAsBytesSync(const [0]);
  }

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
    downloadToFile: llmDownload ??
        (_, __, ___) async => throw 'no network in test',
    loadAsset: (_) async => throw 'no assets in test',
  );
  final gemma = llmLoader == null
      ? GemmaClassifier(
          spec: defaultLlmModel,
          store: llmStore,
          llmTextCall: (prompt) async => 'TROUBLE',
        )
      : GemmaClassifier(
          spec: defaultLlmModel,
          store: llmStore,
          loader: llmLoader,
          loadTimeout: llmLoadTimeout,
        );
  final dispatcher = ComprehensionDispatcher(
    llmClassify: buildLlmClassifyCall(gemma.classifyRaw),
  );
  return DetectionEngine(
    permission: permission,
    capture: capture,
    sttInbox: inbox,
    recorder: recorder ?? _NoopRecorder(),
    stt: stt,
    gemma: gemma,
    dispatcher: dispatcher,
    // One chain for the inbox, whisper AND the engine (see [DetectionEngine]).
    sttChain: sttChain,
    battery: battery,
    cycleInterval: cycleInterval,
    settings: settings,
  );
}

/// Widget tests run in a FakeAsync zone; `SettingsService`/`SttInbox`'s real
/// `dart:io` awaits complete on the real event loop, so give them real time
/// via runAsync, then pump bounded frames — same convention as
/// test/ui/settings_screen_test.dart. Bounded, not `pumpAndSettle`: the
/// recording indicator's `AnimationController` repeats forever, which
/// `pumpAndSettle` would spin on indefinitely.
Future<void> settle(WidgetTester tester) async {
  await tester
      .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 120)));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

Future<void> tapAndSettle(WidgetTester tester, Finder finder) async {
  await tester.runAsync(() async {
    await tester.tap(finder);
    await Future<void>.delayed(const Duration(milliseconds: 200));
  });
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

/// Same convention as test/ui/nuis_screen_test.dart's settleUntil(): keeps
/// pumping bounded frames until [condition] holds or [timeout] elapses, for
/// assertions that depend on a fire-and-forget future (like the review-
/// transcription trigger) settling on its own schedule.
Future<void> settleUntil(WidgetTester tester, bool Function() condition,
    {Duration timeout = const Duration(seconds: 3)}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition() && DateTime.now().isBefore(deadline)) {
    await settle(tester);
  }
}

void main() {
  late Directory tmp;
  late AnalysisStore store;
  late AnalysisService analysis;
  late SettingsService settings;

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('production_screen_test_');
    store = AnalysisStore(
      backend: _FfiBackend(),
      keyProvider: () async => 'production-screen-test-key',
      path: '${tmp.path}/analysis.db',
    );
    await store.open();
    analysis = AnalysisService(store: store, model: DifficultyModel.seeded(7));
    settings = SettingsService(
        supportDirResolver: () async => Directory('${tmp.path}/settings')
          ..createSync());
    // Saving on, the state these tests exercise.
    await settings.update((c) => c.copyWith(nuiPersistenceEnabled: true));
  });

  tearDown(() async {
    await store.close();
    if (await tmp.exists()) {
      await tmp.delete(recursive: true);
    }
  });

  Future<void> pumpScreen(
    WidgetTester tester, {
    DetectionEngine Function({
      required AnalysisService analysis,
      required AppSettings settings,
    })? engineFactory,
    PendingReviewRunner? reviewRunner,
    bool nuiReviewTranscription = true,
    Future<void> Function()? onCaptureStopped,
    Duration stallAfter = downloadStallAfter,
    ValueNotifier<bool>? recording,
    Future<void> Function()? onOpenPhoneSettings,
    MicRouter? micRouter,
  }) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: ProductionScreen(
          analysis: analysis,
          settings: settings,
          engineFactory: engineFactory ??
              ({required analysis, required settings}) =>
                  DetectionEngine.production(
                      analysis: analysis, settings: settings),
          reviewRunner: reviewRunner,
          nuiReviewTranscription: nuiReviewTranscription,
          onCaptureStopped: onCaptureStopped,
          statusRefresh: Duration.zero,
          stallAfter: stallAfter,
          recording: recording,
          onOpenPhoneSettings: onOpenPhoneSettings ?? () async {},
          micRouter: micRouter,
        ),
      ),
    ));
    await settle(tester);
  }

  // The microphone line is always on the tab.
  testWidgets('the idle Record tab names the mic and follows a change',
      (tester) async {
    final channel = FakeMicRouteChannel(const MicEnvironment(
        sdkInt: 30, bluetoothOn: true, devices: [
      AudioDevice(
          id: 10,
          type: AudioDeviceType.bluetoothSco,
          name: 'Jabra',
          address: 'BB:01',
          isSource: true),
    ]));
    final router = MicRouter(channel: channel, debounce: Duration.zero);
    addTearDown(router.dispose);
    await pumpScreen(tester, micRouter: router);
    await tester.runAsync(router.refresh);
    await tester.pump();
    expect(tester.widget<Text>(find.byKey(const Key('record-mic-line'))).data,
        'Mic: Bluetooth headset (Jabra)');

    channel.env = const MicEnvironment(sdkInt: 30, bluetoothOn: false);
    await tester.runAsync(router.refresh);
    await tester.pump();
    expect(tester.widget<Text>(find.byKey(const Key('record-mic-line'))).data,
        'Mic: phone (Bluetooth off)');
  });

  testWidgets('without a headset the Record tab says Mic: phone',
      (tester) async {
    await pumpScreen(tester);
    expect(find.byKey(const Key('record-mic-line')), findsOneWidget);
    expect(find.textContaining('Mic: phone'), findsOneWidget);
  });

  // Nothing on Production asks for the
  // surroundings.
  testWidgets('the Production tab offers no environment selection',
      (tester) async {
    await pumpScreen(tester);
    expect(find.byType(ChoiceChip), findsNothing);
    expect(find.byKey(const Key('environment-picker')), findsNothing);
    expect(find.byKey(const Key('capture-master-switch')), findsOneWidget);
  });

  // A refused permission reads as one plain line, and
  // no status line repeats the switch; one line per status.
  Future<void> refuse(WidgetTester tester, PermissionStatus status,
      {Future<void> Function()? onOpenPhoneSettings}) async {
    final fakeEngineDir =
        Directory.systemTemp.createTempSync('production_screen_engine_');
    addTearDown(() {
      if (fakeEngineDir.existsSync()) {
        fakeEngineDir.deleteSync(recursive: true);
      }
    });
    await pumpScreen(tester,
        engineFactory: ({required analysis, required settings}) =>
            _buildFakeEngine(fakeEngineDir, micStatus: status),
        onOpenPhoneSettings: onOpenPhoneSettings);
    expect(find.textContaining('State:'), findsNothing);
    await tapAndSettle(
        tester, find.byKey(const Key('capture-master-switch')));
    expect(
        tester.widget<Switch>(find.byKey(const Key('capture-master-switch'))).value,
        false);
  }

  testWidgets('a refused microphone permission reads plainly',
      (tester) async {
    await refuse(tester, PermissionStatus.denied);
    expect(
        find.text('Recording needs the microphone. Turn on Record '
            'conversations again and tap Allow.'),
        findsOneWidget);
    expect(find.byKey(const Key('capture-open-settings')), findsNothing);
    expect(find.textContaining('denied'), findsNothing);
  });

  testWidgets('a permanent refusal points to the phone settings',
      (tester) async {
    var opened = 0;
    await refuse(tester, PermissionStatus.permanentlyDenied,
        onOpenPhoneSettings: () async => opened++);
    expect(find.text(micPermanentlyDeniedLine), findsOneWidget);
    expect(
        micPermanentlyDeniedLine,
        'Microphone access is off for ConversationFit. Tap Open phone '
        'settings, allow Microphone, then turn on Record conversations '
        'again.');
    expect(find.textContaining('permanentlyDenied'), findsNothing);
    await tester.tap(find.text('Open phone settings'));
    await tester.pump();
    expect(opened, 1);
  });

  testWidgets('a restricted microphone is said', (tester) async {
    await refuse(tester, PermissionStatus.restricted);
    expect(
        find.text('Microphone access is blocked on this phone, so recording '
            'cannot start.'),
        findsOneWidget);
    expect(find.byKey(const Key('capture-open-settings')), findsNothing);
  });

  testWidgets('the switch and its label read as one node', (tester) async {
    final handle = tester.ensureSemantics();
    await pumpScreen(tester);
    final node =
        tester.getSemantics(find.byKey(const Key('capture-master-switch')));
    expect(node.label, contains('Record conversations'));
    handle.dispose();
  });

  // The failure line clears when Record is shown again
  // after another tab, and the intro stays under it meanwhile.
  testWidgets('the failure line clears when the tab is shown again',
      (tester) async {
    final fakeEngineDir =
        Directory.systemTemp.createTempSync('production_screen_engine_');
    addTearDown(() {
      if (fakeEngineDir.existsSync()) {
        fakeEngineDir.deleteSync(recursive: true);
      }
    });
    await tester.pumpWidget(MaterialApp(
      home: DefaultTabController(
        length: 2,
        child: Scaffold(
          body: ProductionScreen(
            analysis: analysis,
            settings: settings,
            engineFactory: ({required analysis, required settings}) =>
                _buildFakeEngine(fakeEngineDir,
                    micStatus: PermissionStatus.permanentlyDenied),
          ),
        ),
      ),
    ));
    await settle(tester);
    await tapAndSettle(
        tester, find.byKey(const Key('capture-master-switch')));
    const line = micPermanentlyDeniedLine;
    expect(find.text(line), findsOneWidget);
    expect(find.byKey(const Key('record-status')), findsOneWidget);

    final tabs = DefaultTabController.of(
        tester.element(find.byType(ProductionScreen)));
    tabs.index = 1;
    await tester.pump();
    expect(find.text(line), findsOneWidget);
    tabs.index = 0;
    await tester.pump();
    expect(find.text(line), findsNothing);
    expect(find.byKey(const Key('record-status')), findsOneWidget);
  });

  // A text model that does not load ends the recording
  // with the switch off and one plain line, never a spinner left turning.
  for (final (name, loader) in <(String, LlmModelLoader)>[
    ('never answers', (_, __) => Completer<InferenceModel>().future),
    ('throws', (_, __) async => throw StateError('no native library')),
  ]) {
    testWidgets('a text model that $name ends the start plainly',
        (tester) async {
      final fakeEngineDir =
          Directory.systemTemp.createTempSync('production_screen_engine_');
      addTearDown(() {
        if (fakeEngineDir.existsSync()) {
          fakeEngineDir.deleteSync(recursive: true);
        }
      });
      await pumpScreen(tester,
          engineFactory: ({required analysis, required settings}) =>
              _buildFakeEngine(fakeEngineDir, llmLoader: loader));

      await tapAndSettle(
          tester, find.byKey(const Key('capture-master-switch')));
      const line = _textModelLine;
      await settleUntil(tester, () => find.text(line).evaluate().isNotEmpty);

      expect(find.text(line), findsOneWidget);
      // The model on its own muted line under it.
      expect(
          tester
              .widget<Text>(find.byKey(const Key('capture-error-detail')))
              .data,
          'Details: text model');
      expect(
          tester.getTopLeft(find.byKey(const Key('capture-error-detail'))).dy,
          greaterThan(tester.getBottomLeft(find.text(line)).dy - 1));
      expect(
          tester
              .widget<Switch>(find.byKey(const Key('capture-master-switch')))
              .value,
          false);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.textContaining('no native library'), findsNothing);
      // The intro stays under the failure line.
      expect(find.byKey(const Key('record-status')), findsOneWidget);
      expect(
          tester.getTopLeft(find.text(line)).dy <
              tester.getTopLeft(find.byKey(const Key('record-status'))).dy,
          isTrue);
    });
  }

  // Each start failure names its cause and the next step;
  // the switch is the retry.
  test('start failure lines name the download and the next step', () {
    const missing = MissingSttModelException(
        stagedFileName: 'ggml-base.bin', triedSources: []);
    // Says the download is one-time and names the
    // switch and a check.
    const plain = "Recording could not start: the app's one-time download "
        'did not finish. Check your Wi-Fi, then turn on Record conversations '
        'again.';
    expect(startFailureLine(missing), plain);
    // The model is a detail line of its own.
    expect(startFailureDetail(missing), 'Details: speech model');
    // A model that is there but does not load.
    expect(startFailureLine(const LlmModelLoadException('x')),
        'Recording could not start: the app could not load what it needs. '
        'Turn on Record conversations again.');
    const missingText =
        MissingLlmModelException(fileName: 'm', triedSource: 'u');
    expect(startFailureLine(missingText), plain);
    expect(startFailureDetail(missingText), 'Details: text model');
    expect(startFailureLine(StateError('x')), 'Recording could not start.');
    expect(startFailureDetail(StateError('x')), isNull);
  });

  // Plain step lines always name the model.
  test('start step lines name the model', () {
    expect(startStepLine(null), 'Getting ready to record…');
    expect(startStepLine(StartStep.speechModel),
        'Getting ready to record… (speech model)');
    // One size per line.
    expect(startStepLine(StartStep.speechDownload, receivedMb: 1, totalMb: 57),
        'Downloading what the app needs… 1% (1 of 57 MB) (speech model)');
    expect(startStepLine(StartStep.textDownload, receivedMb: 5, totalMb: 2469),
        'Downloading what the app needs… 0% (5 of 2469 MB) (text model)');
    expect(startStepLine(StartStep.textDownload, receivedMb: 5),
        'Downloading what the app needs… 5 MB (text model)');
    expect(
        startStepLine(StartStep.speechDownload,
            receivedMb: 33, totalMb: 57, stalled: true),
        'Waiting for the connection… 57% (33 of 57 MB) (speech model)');
    for (final step in [StartStep.speechDownload, StartStep.textDownload]) {
      expect(startStepSizeLine(step),
          'First start only. Keep Wi-Fi on. Recording continues; cycles are '
          'judged when this finishes.');
    }
    expect(startStepIsDownload(StartStep.textModel), isFalse);
    expect(startStepIsDownload(StartStep.speechDownload), isTrue);
  });

  // No intro; the status facts instead.
  testWidgets('the Record tab shows the status facts and no intro',
      (tester) async {
    await pumpScreen(tester);
    expect(find.byKey(const Key('record-status')), findsOneWidget);
    expect(find.textContaining('We call them NUIs'), findsNothing);
    String value(String key) =>
        tester.widget<Text>(find.byKey(Key(key))).data!;
    expect(value('status-state'), 'Off');
    expect(value('status-cycles'), '-');
    expect(value('last-recording'), 'none yet');
    expect(find.text('Status'), findsOneWidget);
    expect(find.byKey(const Key('manual-flag-button')), findsNothing);
  });

  // Start names the step it is on, from the
  // engine's own phases, and leaves no step line behind when it ends.
  Finder stepLine() => find.byKey(const Key('capture-start-step-line'));

  testWidgets('start names the text model load while it runs',
      (tester) async {
    final fakeEngineDir =
        Directory.systemTemp.createTempSync('production_screen_engine_');
    addTearDown(() {
      if (fakeEngineDir.existsSync()) {
        fakeEngineDir.deleteSync(recursive: true);
      }
    });
    final load = Completer<InferenceModel>();
    await pumpScreen(tester,
        engineFactory: ({required analysis, required settings}) =>
            _buildFakeEngine(fakeEngineDir,
                llmLoader: (_, __) => load.future,
                llmLoadTimeout: const Duration(minutes: 5)));

    await tapAndSettle(
        tester, find.byKey(const Key('capture-master-switch')));
    await settleUntil(tester, () => stepLine().evaluate().isNotEmpty);
    // The model, always.
    expect(find.text('Getting ready to record… (text model)'), findsOneWidget);
    expect(find.byKey(const Key('capture-start-auto-line')), findsNothing);
    expect(find.byKey(const Key('capture-download-progress')), findsNothing);
    // One spinner, leading the step line, none by the switch.
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(
        find.descendant(
            of: find.byKey(const Key('capture-start-spinner')),
            matching: find.byType(CircularProgressIndicator)),
        findsOneWidget);
    expect(
        tester.getTopLeft(find.byKey(const Key('capture-start-spinner'))).dx <
            tester.getTopLeft(stepLine()).dx,
        isTrue);
    // The intro stays while start runs.
    expect(find.byKey(const Key('record-status')), findsOneWidget);
    // Recording already, so the switch is on and usable.
    final starting =
        tester.widget<Switch>(find.byKey(const Key('capture-master-switch')));
    expect(starting.value, isTrue);
    expect(starting.onChanged, isNotNull);
    expect(tester.widget<Text>(find.byKey(const Key('status-state'))).data,
        'Recording');

    load.completeError(StateError('no native library'));
    const line = _textModelLine;
    await settleUntil(tester, () => find.text(line).evaluate().isNotEmpty);
    expect(find.text(line), findsOneWidget);
    expect(stepLine(), findsNothing);
    expect(find.byKey(const Key('record-status')), findsOneWidget);
    expect(
        tester
            .widget<Switch>(find.byKey(const Key('capture-master-switch')))
            .value,
        isFalse);
  });

  // The tab scrolls and wraps at twice the text
  // size on a small phone.
  testWidgets('large text on a small screen lays out without overflow',
      (tester) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final fakeEngineDir =
        Directory.systemTemp.createTempSync('production_screen_engine_');
    addTearDown(() {
      if (fakeEngineDir.existsSync()) {
        fakeEngineDir.deleteSync(recursive: true);
      }
    });
    final download = Completer<void>();
    await tester.pumpWidget(MaterialApp(
      builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: const TextScaler.linear(2.0)),
          child: child!),
      home: Scaffold(
        body: ProductionScreen(
          analysis: analysis,
          settings: settings,
          engineFactory: ({required analysis, required settings}) =>
              _buildFakeEngine(fakeEngineDir,
                  llmLoader: (_, __) async => throw StateError('unused'),
                  llmDownload: (url, target, onProgress) async {
                    onProgress(50 << 20, 100 << 20);
                    await download.future;
                  }),
        ),
      ),
    ));
    await settle(tester);
    expect(tester.takeException(), isNull);

    await tapAndSettle(
        tester, find.byKey(const Key('capture-master-switch')));
    await settleUntil(tester, () => stepLine().evaluate().isNotEmpty);
    expect(find.byKey(const Key('capture-start-auto-line')), findsOneWidget);
    expect(tester.takeException(), isNull);

    download.completeError(const HttpException('Connection closed'));
    await settleUntil(tester,
        () => find.text(_textDownloadLine).evaluate().isNotEmpty);
    expect(tester.takeException(), isNull);
    // The recording stops itself; let that finish before measuring.
    await settle(tester);
    await tester.drag(
        find.byKey(const Key('record-scroll')), const Offset(0, -8000));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    final last = find.byKey(const Key('snippet-result'));
    expect(tester.getBottomLeft(last).dy, lessThanOrEqualTo(640));
  });

  testWidgets('start names a text model download with its percentage',
      (tester) async {
    final fakeEngineDir =
        Directory.systemTemp.createTempSync('production_screen_engine_');
    addTearDown(() {
      if (fakeEngineDir.existsSync()) {
        fakeEngineDir.deleteSync(recursive: true);
      }
    });
    final download = Completer<void>();
    final more = Completer<void>();
    await pumpScreen(tester,
        engineFactory: ({required analysis, required settings}) =>
            _buildFakeEngine(fakeEngineDir,
                llmLoader: (_, __) async => throw StateError('unused'),
                llmDownload: (url, target, onProgress) async {
                  onProgress(50 << 20, 100 << 20);
                  await more.future;
                  onProgress(60 << 20, 100 << 20);
                  await download.future;
                }),
        stallAfter: const Duration(milliseconds: 300));

    await tapAndSettle(
        tester, find.byKey(const Key('capture-master-switch')));
    await settleUntil(tester, () => stepLine().evaluate().isNotEmpty);
    expect(
        find.text('Downloading what the app needs… 50% (50 of 100 MB) '
            '(text model)'),
        findsOneWidget);
    // A bar at one half and the sizes on their own line.
    expect(
        tester
            .widget<LinearProgressIndicator>(
                find.byKey(const Key('capture-download-progress')))
            .value,
        0.5);
    expect(
        find.text('First start only. Keep Wi-Fi on. Recording continues; '
            'cycles are judged when this finishes.'),
        findsOneWidget);

    // No new megabyte for the stall time: the line waits for the
    // connection.
    await settleUntil(
        tester,
        () => find
            .textContaining('Waiting for the connection')
            .evaluate()
            .isNotEmpty);
    expect(
        find.text('Waiting for the connection… 50% (50 of 100 MB) '
            '(text model)'),
        findsOneWidget);
    // A new megabyte: downloading again.
    more.complete();
    await settleUntil(
        tester,
        () => find
            .text('Downloading what the app needs… 60% (60 of 100 MB) '
                '(text model)')
            .evaluate()
            .isNotEmpty);
    expect(find.textContaining('Waiting for the connection'), findsNothing);
    expect(find.byKey(const Key('record-status')), findsOneWidget);
    // Recording already: the flag button is there while the model loads.
    expect(find.byKey(const Key('manual-flag-button')), findsOneWidget);

    download.completeError(const HttpException('Connection closed'));
    const line = _textDownloadLine;
    await settleUntil(tester, () => find.text(line).evaluate().isNotEmpty);
    expect(find.text(line), findsOneWidget);
    expect(stepLine(), findsNothing);
    expect(
        tester
            .widget<Switch>(find.byKey(const Key('capture-master-switch')))
            .value,
        false);
  });

  // ------------------------------------------------------------------
  // ------------------------------------------------------------------

  /// Each battery test drives the screen with its own reader, so an
  /// assertion that NOTHING is shown can first prove a reading was taken.
  Future<FakeBatteryReader> pumpWithBattery(
    WidgetTester tester,
    BatteryStatus? status, {
    Duration? cycleInterval = const Duration(milliseconds: 100),
  }) async {
    final fakeEngineDir =
        Directory.systemTemp.createTempSync('production_screen_engine_');
    addTearDown(() {
      if (fakeEngineDir.existsSync()) {
        fakeEngineDir.deleteSync(recursive: true);
      }
    });
    final reader = FakeBatteryReader.fixed(status);
    await pumpScreen(tester,
        engineFactory: ({required analysis, required settings}) =>
            _buildFakeEngine(
              fakeEngineDir,
              battery: reader,
              // Short enough by default that a cycle, and with it a reading,
              // lands inside the first settle. Null schedules no cycle at
              // all, for the one test that must show the START taking no
              // reading.
              cycleInterval: cycleInterval,
            ));
    return reader;
  }

  testWidgets(
      'under 10 percent and unplugged, the warning names the level and '
      'capture keeps running', (tester) async {
    final reader = await pumpWithBattery(
        tester, const BatteryStatus(levelPercent: 9, isCharging: false));

    await tapAndSettle(
        tester, find.byKey(const Key('capture-master-switch')));
    await settleUntil(tester,
        () => find.byKey(const Key('low-battery-banner')).evaluate().isNotEmpty);

    expect(find.byKey(const Key('low-battery-banner')), findsOneWidget);
    expect(
        find.text('Battery at 9%, not charging. Recording keeps running; '
            'the phone may shut down.'),
        findsOneWidget);
    expect(
        tester
            .widget<Switch>(find.byKey(const Key('capture-master-switch')))
            .value,
        true,
        reason: 'the warning says something, it does not do anything');
    expect(find.byKey(const Key('recording-indicator')), findsOneWidget);
    expect(reader.reads, greaterThan(0));

    await tapAndSettle(
        tester, find.byKey(const Key('capture-master-switch')));
  });

  testWidgets('the same level while charging says nothing', (tester) async {
    final reader = await pumpWithBattery(
        tester, const BatteryStatus(levelPercent: 9, isCharging: true));

    await tapAndSettle(
        tester, find.byKey(const Key('capture-master-switch')));
    await settleUntil(tester, () => reader.reads > 0);

    expect(reader.reads, greaterThan(0),
        reason: 'the absence below has to be an absence of WARNING, not of '
            'a reading');
    expect(find.byKey(const Key('low-battery-banner')), findsNothing);
    expect(
        tester
            .widget<Switch>(find.byKey(const Key('capture-master-switch')))
            .value,
        true);

    await tapAndSettle(
        tester, find.byKey(const Key('capture-master-switch')));
  });

  testWidgets('at the threshold itself nothing is said', (tester) async {
    final reader = await pumpWithBattery(
        tester, const BatteryStatus(levelPercent: 10, isCharging: false));

    await tapAndSettle(
        tester, find.byKey(const Key('capture-master-switch')));
    await settleUntil(tester, () => reader.reads > 0);

    expect(reader.reads, greaterThan(0));
    expect(find.byKey(const Key('low-battery-banner')), findsNothing,
        reason: 'the warning is under 10 percent, not at it');

    await tapAndSettle(
        tester, find.byKey(const Key('capture-master-switch')));
  });

  testWidgets('a reader with no reading says nothing', (tester) async {
    final reader = await pumpWithBattery(tester, null);

    await tapAndSettle(
        tester, find.byKey(const Key('capture-master-switch')));
    await settleUntil(tester, () => reader.reads > 0);

    expect(reader.reads, greaterThan(0));
    expect(find.byKey(const Key('low-battery-banner')), findsNothing);
    expect(
        tester
            .widget<Switch>(find.byKey(const Key('capture-master-switch')))
            .value,
        true);

    await tapAndSettle(
        tester, find.byKey(const Key('capture-master-switch')));
  });

  testWidgets('stopping capture takes the warning away', (tester) async {
    await pumpWithBattery(
        tester, const BatteryStatus(levelPercent: 9, isCharging: false));

    await tapAndSettle(
        tester, find.byKey(const Key('capture-master-switch')));
    await settleUntil(tester,
        () => find.byKey(const Key('low-battery-banner')).evaluate().isNotEmpty);
    expect(find.byKey(const Key('low-battery-banner')), findsOneWidget);

    await tapAndSettle(
        tester, find.byKey(const Key('capture-master-switch')));

    expect(
        tester
            .widget<Switch>(find.byKey(const Key('capture-master-switch')))
            .value,
        false);
    expect(find.byKey(const Key('low-battery-banner')), findsNothing,
        reason: 'a phone that is not capturing has nothing to warn about');
  });

  // Settings keeps "Delete all data" off while
  // this is true.
  testWidgets('the recording state follows start and stop', (tester) async {
    final engineDir =
        Directory.systemTemp.createTempSync('production_screen_engine_');
    addTearDown(() => engineDir.deleteSync(recursive: true));
    final recording = ValueNotifier(false);
    addTearDown(recording.dispose);
    await pumpScreen(tester,
        recording: recording,
        engineFactory: ({required analysis, required settings}) =>
            _buildFakeEngine(engineDir, cycleInterval: null));
    expect(recording.value, isFalse);

    await tapAndSettle(
        tester, find.byKey(const Key('capture-master-switch')));
    expect(recording.value, isTrue);

    await tapAndSettle(
        tester, find.byKey(const Key('capture-master-switch')));
    expect(recording.value, isFalse);
  });

  testWidgets('capture starts at 1 percent and unplugged', (tester) async {
    // No cycle timer: the start sequence is the whole subject here, and with
    // nothing else reading the battery, `reads` below is a statement about
    // `start()` alone.
    final reader = await pumpWithBattery(
        tester, const BatteryStatus(levelPercent: 1, isCharging: false),
        cycleInterval: null);

    await tapAndSettle(
        tester, find.byKey(const Key('capture-master-switch')));

    expect(
        tester
            .widget<Switch>(find.byKey(const Key('capture-master-switch')))
            .value,
        true,
        reason: 'the battery never refuses a start');
    expect(find.byKey(const Key('recording-indicator')), findsOneWidget);
    expect(reader.reads, 0,
        reason: 'the start sequence takes no reading, so nothing there can '
            'refuse it');
    expect(find.byKey(const Key('low-battery-banner')), findsNothing,
        reason: 'no cycle has run, so there is no reading to warn from');

    await tapAndSettle(
        tester, find.byKey(const Key('capture-master-switch')));
  });

  testWidgets('switch renders off, status shown, no flag control and no '
      'indicator while not capturing', (tester) async {
    await pumpScreen(tester);

    expect(
        tester.widget<Switch>(find.byKey(const Key('capture-master-switch'))).value,
        false);
    expect(find.byKey(const Key('manual-flag-button')), findsNothing);
    // The status facts, no intro.
    expect(find.byKey(const Key('record-status')), findsOneWidget);
    expect(find.textContaining('Everything stays on this phone'),
        findsNothing);
    expect(find.byKey(const Key('recording-indicator')), findsNothing);
  });

  testWidgets('a microphone that dies says why recording stopped',
      (tester) async {
    final fakeEngineDir =
        Directory.systemTemp.createTempSync('production_screen_engine_');
    addTearDown(() {
      if (fakeEngineDir.existsSync()) {
        fakeEngineDir.deleteSync(recursive: true);
      }
    });
    await pumpScreen(tester,
        engineFactory: ({required analysis, required settings}) =>
            _buildFakeEngine(fakeEngineDir,
                recorder: _DyingRecorder(),
                cycleInterval: const Duration(milliseconds: 100)));

    await tapAndSettle(
        tester, find.byKey(const Key('capture-master-switch')));
    await settleUntil(tester,
        () => find.byKey(const Key('capture-error-line')).evaluate().isNotEmpty);

    expect(
        find.text('Recording stopped: the microphone stopped working. '
            'Turn recording on again.'),
        findsOneWidget);
    expect(
        tester
            .widget<Switch>(find.byKey(const Key('capture-master-switch')))
            .value,
        false);
  });

  testWidgets(
      'turning the switch on starts capture: indicator visible, flag '
      'enabled, switch on; turning it off stops capture and hides the '
      'indicator', (tester) async {
    final fakeEngineDir =
        Directory.systemTemp.createTempSync('production_screen_engine_');
    addTearDown(() {
      if (fakeEngineDir.existsSync()) {
        fakeEngineDir.deleteSync(recursive: true);
      }
    });

    await tester.runAsync(() => settings.update(
        (c) => c.copyWith(testSessionRecordingEnabled: false)));
    await pumpScreen(tester,
        engineFactory: ({required analysis, required settings}) =>
            _buildFakeEngine(fakeEngineDir));

    await tapAndSettle(
        tester, find.byKey(const Key('capture-master-switch')));

    expect(
        tester.widget<Switch>(find.byKey(const Key('capture-master-switch'))).value,
        true);
    expect(find.byKey(const Key('recording-indicator')), findsOneWidget);
    expect(find.byKey(const Key('test-mode-line')), findsNothing);
    expect(
        tester
            .widget<OutlinedButton>(find.byKey(const Key('manual-flag-button')))
            .onPressed,
        isNotNull);
    expect(find.byKey(const Key('record-status')), findsOneWidget);
    // The debug button always shows, enabled while recording.
    TextButton runSnippet() => tester.widget<TextButton>(
        find.byKey(const Key('run-snippet-button')));
    expect(find.text('Developer options'), findsNothing);
    expect(runSnippet().onPressed, isNotNull);
    expect(tester.widget<Text>(find.byKey(const Key('status-state'))).data,
        'Recording');

    await tapAndSettle(
        tester, find.byKey(const Key('capture-master-switch')));
    expect(runSnippet().onPressed, isNull);
    // The recording stays said after the stop.
    expect(
        tester.widget<Text>(find.byKey(const Key('last-recording'))).data,
        matches(RegExp(r'^0:\d\d, 0 NUIs$')));

    expect(
        tester.widget<Switch>(find.byKey(const Key('capture-master-switch'))).value,
        false);
    expect(find.byKey(const Key('recording-indicator')), findsNothing);
    expect(find.byKey(const Key('manual-flag-button')), findsNothing);
    expect(find.byKey(const Key('record-status')), findsOneWidget);
  });

  // Test mode is said on the tab, also
  // with developer options off.
  testWidgets('a session recording every cycle says test mode',
      (tester) async {
    final fakeEngineDir =
        Directory.systemTemp.createTempSync('production_screen_engine_');
    addTearDown(() {
      if (fakeEngineDir.existsSync()) {
        fakeEngineDir.deleteSync(recursive: true);
      }
    });
    await tester.runAsync(() => settings
        .update((c) => c.copyWith(testSessionRecordingEnabled: true)));
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: ProductionScreen(
          analysis: analysis,
          settings: settings,
          engineFactory: ({required analysis, required settings}) =>
              _buildFakeEngine(fakeEngineDir),
        ),
      ),
    ));
    await settle(tester);
    expect(find.byKey(const Key('test-mode-line')), findsNothing);

    await tapAndSettle(
        tester, find.byKey(const Key('capture-master-switch')));
    expect(
        find.text('Test mode: all audio and text are saved on this device.'),
        findsOneWidget);

    await tapAndSettle(
        tester, find.byKey(const Key('capture-master-switch')));
    expect(find.byKey(const Key('test-mode-line')), findsNothing);
  });

  testWidgets(
      'stopping capture triggers the review-transcription pass when the '
      'flag is on',
      (tester) async {
    final fakeEngineDir =
        Directory.systemTemp.createTempSync('production_screen_engine_');
    addTearDown(() {
      if (fakeEngineDir.existsSync()) {
        fakeEngineDir.deleteSync(recursive: true);
      }
    });

    final service = _RecordingTranscriptionService();
    final runner =
        PendingReviewRunner(
            reader: _FakeNuiReader([_inSessionBundle]), service: service);
    addTearDown(runner.dispose);

    await pumpScreen(
      tester,
      engineFactory: ({required analysis, required settings}) =>
          _buildFakeEngine(fakeEngineDir),
      reviewRunner: runner,
      nuiReviewTranscription: true,
    );

    await tapAndSettle(tester, find.byKey(const Key('capture-master-switch')));
    await tapAndSettle(tester, find.byKey(const Key('capture-master-switch')));

    await settleUntil(tester, () => service.calls.isNotEmpty);
    expect(service.calls, [_inSessionBundle]);
  });

  testWidgets(
      'stopping capture runs the shell hook', (tester) async {
    final fakeEngineDir =
        Directory.systemTemp.createTempSync('production_screen_engine_');
    addTearDown(() {
      if (fakeEngineDir.existsSync()) {
        fakeEngineDir.deleteSync(recursive: true);
      }
    });
    var stopped = 0;
    await pumpScreen(
      tester,
      engineFactory: ({required analysis, required settings}) =>
          _buildFakeEngine(fakeEngineDir),
      onCaptureStopped: () async => stopped++,
    );

    await tapAndSettle(tester, find.byKey(const Key('capture-master-switch')));
    expect(stopped, 0);
    await tapAndSettle(tester, find.byKey(const Key('capture-master-switch')));
    await settleUntil(tester, () => stopped > 0);
    expect(stopped, 1);
  });

  testWidgets(
      'stopping capture bounds the pass to the session that just ran',
      (tester) async {
    final fakeEngineDir =
        Directory.systemTemp.createTempSync('production_screen_engine_');
    addTearDown(() {
      if (fakeEngineDir.existsSync()) {
        fakeEngineDir.deleteSync(recursive: true);
      }
    });

    final beforeStart = DateTime.now().toUtc();
    final olderStamp = beforeStart
        .subtract(const Duration(days: 365))
        .toIso8601String()
        .replaceAll(RegExp(r'[-:]'), '')
        .split('.')
        .first;
    final service = _RecordingTranscriptionService();
    final runner = _RecordingRunner(
      reader: _FakeNuiReader(
          [_inSessionBundle, '${olderStamp}Z-autodetected']),
      service: service,
    );
    addTearDown(runner.dispose);

    await pumpScreen(
      tester,
      engineFactory: ({required analysis, required settings}) =>
          _buildFakeEngine(fakeEngineDir),
      reviewRunner: runner,
      nuiReviewTranscription: true,
    );

    await tapAndSettle(tester, find.byKey(const Key('capture-master-switch')));
    final afterStart = DateTime.now().toUtc();
    await tapAndSettle(tester, find.byKey(const Key('capture-master-switch')));

    await settleUntil(tester, () => runner.called);
    expect(runner.since, isNotNull,
        reason: 'an unbounded pass queues every provisional bundle');
    expect(runner.since!.isBefore(beforeStart), isFalse,
        reason: 'the bound is the instant the session started');
    expect(runner.since!.isAfter(afterStart), isFalse);
    expect(runner.since!.isUtc, isTrue);

    await settleUntil(tester, () => service.calls.isNotEmpty);
    expect(service.calls, [_inSessionBundle],
        reason: 'the older bundle predates this session and is left for '
            'the on-open path');
  });

  testWidgets(
      'stopping capture does not trigger the pass when the flag is off',
      (tester) async {
    final fakeEngineDir =
        Directory.systemTemp.createTempSync('production_screen_engine_');
    addTearDown(() {
      if (fakeEngineDir.existsSync()) {
        fakeEngineDir.deleteSync(recursive: true);
      }
    });

    final service = _RecordingTranscriptionService();
    final runner =
        PendingReviewRunner(
            reader: _FakeNuiReader([_inSessionBundle]), service: service);
    addTearDown(runner.dispose);

    await pumpScreen(
      tester,
      engineFactory: ({required analysis, required settings}) =>
          _buildFakeEngine(fakeEngineDir),
      reviewRunner: runner,
      nuiReviewTranscription: false,
    );

    await tapAndSettle(tester, find.byKey(const Key('capture-master-switch')));
    await tapAndSettle(tester, find.byKey(const Key('capture-master-switch')));

    // Give an errant trigger a chance to run before asserting silence.
    await settle(tester);
    expect(service.calls, isEmpty);
  });

  testWidgets(
      'flag control opens the replay review sheet (rework-manual-flag-'
      'replay-selection)', (tester) async {
    final fakeEngineDir =
        Directory.systemTemp.createTempSync('production_screen_engine_');
    addTearDown(() {
      if (fakeEngineDir.existsSync()) {
        fakeEngineDir.deleteSync(recursive: true);
      }
    });

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: ProductionScreen(
          analysis: analysis,
          settings: settings,
          engineFactory: ({required analysis, required settings}) =>
              _buildFakeEngine(fakeEngineDir),
          // The real just_audio-backed player would hit a platform audio
          // session that doesn't exist in the widget-test harness.
          flagReviewPlayerFactory: StubBufferReplayPlayer.new,
        ),
      ),
    ));
    await settle(tester);
    await tapAndSettle(
        tester, find.byKey(const Key('capture-master-switch')));

    // Not pumpAndSettle (see this file's `settle` doc): the production
    // screen's recording indicator keeps an AnimationController repeating
    // forever underneath the sheet.
    await tester.tap(find.byKey(const Key('manual-flag-button')));
    await settle(tester);

    expect(find.text('Flag an NUI'), findsOneWidget);
    expect(find.byKey(const Key('flag-review-scrubber')), findsOneWidget);

    // This test ends with capture RUNNING, so tearing the tree down fires
    // the engine's unawaited async dispose. Each
    // teardown step's wait holds a Timer until the step's future
    // completes; left alone, one of those timers is still pending when
    // flutter_test verifies invariants and the test fails. Dispose inside
    // the test body instead and drain the teardown chain: each round gives
    // dart:io futures real time (runAsync) and then advances the fake clock
    // past the wait ceiling, so every wait timer is either cancelled by its
    // completed step or fired and abandoned.
    await tester.pumpWidget(const SizedBox());
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(seconds: 6));
    }
  });

  testWidgets(
      'a mic stream that dies and cannot be restarted turns the switch back '
      'off and says why', (tester) async {
    final fakeEngineDir =
        Directory.systemTemp.createTempSync('production_screen_engine_');
    addTearDown(() {
      if (fakeEngineDir.existsSync()) {
        fakeEngineDir.deleteSync(recursive: true);
      }
    });
    final recorder = _DeadStreamRecorder();

    await pumpScreen(tester,
        engineFactory: ({required analysis, required settings}) =>
            _buildFakeEngine(fakeEngineDir, recorder: recorder));
    await tapAndSettle(
        tester, find.byKey(const Key('capture-master-switch')));
    expect(
        tester.widget<Switch>(find.byKey(const Key('capture-master-switch'))).value,
        true);

    // The mic goes away mid-session, then a cycle runs.
    recorder.killStream();
    await tapAndSettle(tester, find.text('Run snippet (debug)'));

    // A dead mic stream turns the switch off and shows the reason.
    expect(
        tester.widget<Switch>(find.byKey(const Key('capture-master-switch'))).value,
        false);
    expect(find.byKey(const Key('recording-indicator')), findsNothing);
    expect(find.textContaining('could not be restarted'), findsOneWidget);
  });

  // ------------------------------------------------------------------
  // ------------------------------------------------------------------

  /// Turns capture on over a [_ParkedReadRecorder], waits for a cycle to
  /// park in its window read, then turns capture off without letting the
  /// stop finish: the screen is left in the stop's final phase.
  Future<_ParkedReadRecorder> pumpIntoFinishingPhase(
      WidgetTester tester) async {
    final fakeEngineDir =
        Directory.systemTemp.createTempSync('production_screen_engine_');
    addTearDown(() {
      if (fakeEngineDir.existsSync()) {
        fakeEngineDir.deleteSync(recursive: true);
      }
    });
    final recorder = _ParkedReadRecorder();
    await pumpScreen(tester,
        engineFactory: ({required analysis, required settings}) =>
            _buildFakeEngine(
              fakeEngineDir,
              recorder: recorder,
              cycleInterval: const Duration(milliseconds: 100),
            ));

    await tapAndSettle(
        tester, find.byKey(const Key('capture-master-switch')));
    await settleUntil(tester, () => recorder.parkedRead);
    expect(recorder.parkedRead, isTrue);
    expect(find.byKey(const Key('recording-indicator')), findsOneWidget);

    await tapAndSettle(
        tester, find.byKey(const Key('capture-master-switch')));
    return recorder;
  }

  testWidgets(
      'while stop waits for the cycle in flight, the finishing line shows '
      'and the Recording dot is hidden', (tester) async {
    final recorder = await pumpIntoFinishingPhase(tester);

    expect(find.byKey(const Key('capture-finishing-line')), findsOneWidget);
    expect(find.text('Saving the last moments…'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(find.byKey(const Key('recording-indicator')), findsNothing);

    // Let the stop finish so the test ends with the engine torn down.
    recorder.release();
    await settleUntil(
        tester,
        () => find
            .byKey(const Key('capture-finishing-line'))
            .evaluate()
            .isEmpty);
  });

  testWidgets(
      'once the cycle in flight is over and stop completes, the finishing '
      'line is gone and the switch is off', (tester) async {
    final recorder = await pumpIntoFinishingPhase(tester);
    expect(find.byKey(const Key('capture-finishing-line')), findsOneWidget);

    recorder.release();
    await settleUntil(
        tester,
        () => !tester
            .widget<Switch>(find.byKey(const Key('capture-master-switch')))
            .value);

    expect(find.byKey(const Key('capture-finishing-line')), findsNothing);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.byKey(const Key('recording-indicator')), findsNothing);
    expect(
        tester.widget<Switch>(find.byKey(const Key('capture-master-switch'))).value,
        false);
  });

  // The mic is already released while stop runs,
  // so "Flag NUI" is gone until the stop returns.
  testWidgets('Flag NUI is absent while recording stops', (tester) async {
    final fakeEngineDir =
        Directory.systemTemp.createTempSync('production_screen_engine_');
    addTearDown(() {
      if (fakeEngineDir.existsSync()) {
        fakeEngineDir.deleteSync(recursive: true);
      }
    });
    final recorder = _SlowStopRecorder();
    await pumpScreen(tester,
        engineFactory: ({required analysis, required settings}) =>
            _buildFakeEngine(fakeEngineDir, recorder: recorder));

    await tapAndSettle(
        tester, find.byKey(const Key('capture-master-switch')));
    expect(find.byKey(const Key('manual-flag-button')), findsOneWidget);

    await tapAndSettle(
        tester, find.byKey(const Key('capture-master-switch')));
    expect(find.byKey(const Key('manual-flag-button')), findsNothing);

    recorder.release.complete();
    await settleUntil(
        tester,
        () =>
            tester.widget<Text>(find.byKey(const Key('status-state'))).data ==
            'Off');
    expect(find.byKey(const Key('record-status')), findsOneWidget);
    expect(find.byKey(const Key('manual-flag-button')), findsNothing);
    expect(
        tester.widget<Switch>(find.byKey(const Key('capture-master-switch'))).value,
        false);
  });
}

/// The line a text model that is there but does not load shows once the
/// recording stops; the model is on a detail line of its own.
const _textModelLine = 'Recording stopped: the app could not load '
    'what it needs. Turn on Record conversations again.';

/// A text model still missing after its download.
const _textDownloadLine = "Recording stopped: the app's one-time "
    'download did not finish. Check your Wi-Fi, then turn on Record '
    'conversations again.';
