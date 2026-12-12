/// Engine microphone routing: the route is acquired at
/// start, the recorder follows a device change while recording without
/// stopping, every cycle and bundle stores the microphone, the
/// notification names it, and stop releases the route.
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
import 'package:conversationfit/features/audio_capture/mic_route.dart';
import 'package:conversationfit/features/audio_capture/mic_router.dart';
import 'package:conversationfit/features/audio_capture/ring_buffer.dart';
import 'package:conversationfit/features/comprehension/comprehension_dispatcher.dart';
import 'package:conversationfit/features/learning/difficulty_model.dart';
import 'package:conversationfit/features/learning/model_store.dart';
import 'package:conversationfit/features/nuis/nui_severity.dart';
import 'package:conversationfit/features/nuis/nui_writer.dart';
import 'package:conversationfit/features/nuis/snippet_encoder.dart';
import 'package:conversationfit/features/nuis/transcript_log.dart';
import 'package:conversationfit/features/settings/app_settings.dart';
import 'package:conversationfit/features/storage/analysis_store.dart';
import 'package:conversationfit/features/stt/stt_config.dart';
import 'package:conversationfit/features/stt/stt_inbox.dart';
import 'package:conversationfit/features/stt/stt_model_store.dart';
import 'package:conversationfit/features/stt/stt_serial.dart';
import 'package:conversationfit/features/stt/whisper_stt_engine.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:whisper_ggml/whisper_ggml.dart';

import 'features/audio_capture/mic_router_test.dart' show FakeMicRouteChannel;

class _FakeCaptureApi implements ForegroundTaskApi, NotificationTextUpdater {
  bool running = false;
  final texts = <String>[];

  @override
  Future<void> updateText(String text) async => texts.add(text);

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


class _SpyNuiWriter extends NuiWriter {
  final mics = <String?>[];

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
    mics.add(mic);
    return NuiBundleResult(
      bundleName: '21000102T03000${mics.length}Z-autodetected',
      bundleDirPath: '/fake/incidents/x',
      audioFormat: EncodeResult.formatWav,
    );
  }

  @override
  Future<List<String>> enforceRetention({
    int cap = 50,
    String? keepBundle,
  }) async =>
      const [];
}

/// Recorder that records which microphone it was pointed at and whether a
/// switch cleared anything.
class _SwitchableRecorder
    implements RecordingSource, SpanReadableSource, MicInputSource {
  final RingBuffer buffer;
  bool _started = false;
  final used = <MicChoice>[];
  final switched = <MicChoice>[];
  int stops = 0;

  _SwitchableRecorder(this.buffer);

  @override
  void useInput(MicChoice choice) => used.add(choice);

  @override
  Future<void> switchInput(MicChoice choice) async {
    switched.add(choice);
  }

  @override
  bool get isRecording => _started;

  @override
  Future<void> start() async => _started = true;

  @override
  Future<void> stop() async {
    stops++;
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

  @override
  SpanRead readSpan({
    required Duration offsetFromNewest,
    required Duration length,
  }) =>
      buffer.readSpan(offsetFromNewest: offsetFromNewest, length: length);
}

const _builtin = AudioDevice(
    id: 1, type: AudioDeviceType.builtinMic, name: 'ONEPLUS', isSource: true);
const _scoIn = AudioDevice(
    id: 10,
    type: AudioDeviceType.bluetoothSco,
    name: 'Jabra',
    address: 'BB:01',
    isSource: true);

MicEnvironment _env(List<AudioDevice> devices) => MicEnvironment(
    sdkInt: 30, bluetoothOn: true, devices: [_builtin, ...devices]);

DetectionEngine _buildEngine({
  required Directory tmpDir,
  required AnalysisService analysis,
  required _SwitchableRecorder recorder,
  required _FakeCaptureApi captureApi,
  required MicRouter router,
  required _SpyNuiWriter writer,
}) {
  final modelDir = Directory('${tmpDir.path}/models')..createSync();
  File('${modelDir.path}/ggml-tiny.bin').writeAsBytesSync(const [0]);
  File('${modelDir.path}/ggml-tiny.bin.variant')
      .writeAsStringSync(SttQuantization.q5_1.fileSuffix);
  final sttChain = SttSerialChain();
  final inbox = SttInbox(cacheDirResolver: () async => tmpDir, chain: sttChain);
  final stt = WhisperSttEngine(
    spec: const SttModelSpec(
      model: WhisperModel.tiny,
      quantization: SttQuantization.q5_1,
    ),
    store: SttModelStore(
      modelDirResolver: () async => modelDir.path,
      downloadBytes: (_) async => throw 'no network in test',
      loadAsset: (_) async => throw 'no assets in test',
    ),
    inbox: inbox,
    chain: sttChain,
    transcribe: ({required model, required audioPath, required language}) async =>
        'Hä? Was?',
  );
  return DetectionEngine(
    permission: MicPermission(
      checker: () async => PermissionStatus.denied,
      requester: () async => PermissionStatus.granted,
    ),
    capture: CaptureService(api: captureApi),
    sttInbox: inbox,
    recorder: recorder,
    stt: stt,
    gemma: null,
    dispatcher: ComprehensionDispatcher(llmClassify: null),
    sttChain: sttChain,
    analysis: analysis,
    settings: const AppSettings(nuiPersistenceEnabled: true),
    nuiWriter: writer,
    micRouter: router,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmpDir;
  setUp(() async {
    tmpDir = await Directory.systemTemp.createTemp('engine_mic_test_');
  });
  tearDown(() async {
    if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
  });

  test('start routes the headset, cycles store it, a switch keeps recording',
      () async {
    final analysis = await _buildAnalysisService(tmpDir);
    addTearDown(analysis.dispose);
    final channel = FakeMicRouteChannel(_env(const [_scoIn]));
    final router = MicRouter(channel: channel, debounce: Duration.zero);
    addTearDown(router.dispose);
    final buffer = RingBuffer(
        windowSize: const Duration(seconds: 60), sampleRateHz: 1000);
    buffer.push(List<int>.generate(40000, (i) => 1 + (i % 100)));
    final recorder = _SwitchableRecorder(buffer);
    final captureApi = _FakeCaptureApi();
    final writer = _SpyNuiWriter();
    final engine = _buildEngine(
      tmpDir: tmpDir,
      analysis: analysis,
      recorder: recorder,
      captureApi: captureApi,
      router: router,
      writer: writer,
    );

    expect(await engine.start(), isA<StartedOk>());
    expect(channel.routes.single.method, MicRouteMethod.sco);
    expect(recorder.used.single.line, 'Mic: Bluetooth headset (Jabra)');
    await pumpEventQueue();
    expect(captureApi.texts.last, 'Mic: Bluetooth headset (Jabra)');

    await engine.runOnce();
    var events = await analysis.store.events();
    expect(events.last.mic, 'Bluetooth headset (Jabra)');
    expect(writer.mics.last, 'Bluetooth headset (Jabra)');

    // The headset goes away mid-recording.
    channel.env = _env(const []);
    channel.emit(MicRouteEvent.devicesChanged);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await router.refresh();
    await pumpEventQueue();
    expect(recorder.switched.single.kind, MicKind.phone);
    expect(recorder.stops, 0, reason: 'a switch never stops the recording');
    expect(engine.isRunning, isTrue);
    expect(captureApi.texts.last, 'Mic: phone');

    await engine.runOnce();
    events = await analysis.store.events();
    expect(events.last.mic, 'phone');

    final releasesBefore = channel.releases;
    await engine.stop();
    expect(channel.releases, greaterThan(releasesBefore));
    expect(router.acquired, isFalse);
    await engine.dispose();
  });

  test('without a router nothing is stored as the mic', () async {
    final analysis = await _buildAnalysisService(tmpDir);
    addTearDown(analysis.dispose);
    final buffer = RingBuffer(
        windowSize: const Duration(seconds: 60), sampleRateHz: 1000);
    final recorder = _SwitchableRecorder(buffer);
    final modelDir = Directory('${tmpDir.path}/models')..createSync();
    File('${modelDir.path}/ggml-tiny.bin').writeAsBytesSync(const [0]);
    File('${modelDir.path}/ggml-tiny.bin.variant')
        .writeAsStringSync(SttQuantization.q5_1.fileSuffix);
    final sttChain = SttSerialChain();
    final inbox =
        SttInbox(cacheDirResolver: () async => tmpDir, chain: sttChain);
    final engine = DetectionEngine(
      permission: MicPermission(
        checker: () async => PermissionStatus.granted,
        requester: () async => PermissionStatus.granted,
      ),
      capture: CaptureService(api: _FakeCaptureApi()),
      sttInbox: inbox,
      recorder: recorder,
      stt: WhisperSttEngine(
        spec: const SttModelSpec(
          model: WhisperModel.tiny,
          quantization: SttQuantization.q5_1,
        ),
        store: SttModelStore(
          modelDirResolver: () async => modelDir.path,
          downloadBytes: (_) async => throw 'no network in test',
          loadAsset: (_) async => throw 'no assets in test',
        ),
        inbox: inbox,
        chain: sttChain,
        transcribe: (
                {required model, required audioPath, required language}) async =>
            'ja gut',
      ),
      gemma: null,
      dispatcher: ComprehensionDispatcher(llmClassify: null),
      sttChain: sttChain,
      analysis: analysis,
      nuiWriter: _SpyNuiWriter(),
    );
    expect(await engine.start(), isA<StartedOk>());
    await engine.runOnce();
    expect((await analysis.store.events()).last.mic, isNull);
    expect(recorder.used, isEmpty);
    await engine.stop();
    await engine.dispose();
  });
}
