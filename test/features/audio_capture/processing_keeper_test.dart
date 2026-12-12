import 'dart:io';

import 'package:conversationfit/features/audio_capture/capture_service.dart';
import 'package:conversationfit/features/audio_capture/processing_keeper.dart';
import 'package:conversationfit/features/nuis/cycle_redetector.dart';
import 'package:conversationfit/features/nuis/nui_reader.dart';
import 'package:conversationfit/features/nuis/nui_transcription_service.dart';
import 'package:conversationfit/features/nuis/pending_review_runner.dart';
import 'package:conversationfit/features/nuis/session_recorder.dart';
import 'package:conversationfit/features/nuis/snippet_encoder.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:flutter_test/flutter_test.dart';

/// Fake plugin: one service at a time, remembers the types it was started
/// with and the last notification text.
class _Api implements ForegroundTaskApi, ServiceTypeStarter, NotificationTextUpdater {
  bool running = false;
  final List<List<ForegroundServiceTypes>> starts = [];
  final List<String> texts = [];
  int stops = 0;

  @override
  Future<void> init({
    required AndroidNotificationOptions androidNotificationOptions,
    required IOSNotificationOptions iosNotificationOptions,
    required ForegroundTaskOptions foregroundTaskOptions,
  }) async {}

  @override
  Future<ServiceRequestResult> startServiceTyped({
    required int serviceId,
    required String notificationTitle,
    required String notificationText,
    required Function callback,
    required List<ForegroundServiceTypes> serviceTypes,
  }) async {
    starts.add(serviceTypes);
    texts.add(notificationText);
    running = true;
    return ServiceRequestSuccess();
  }

  @override
  Future<ServiceRequestResult> startService({
    required int serviceId,
    required String notificationTitle,
    required String notificationText,
    required Function callback,
  }) =>
      throw UnimplementedError();

  @override
  Future<ServiceRequestResult> stopService() async {
    stops++;
    running = false;
    return ServiceRequestSuccess();
  }

  @override
  Future<bool> isRunningService() async => running;

  @override
  Future<void> updateText(String text) async => texts.add(text);
}

class _EmptyReader implements NuiReader {
  @override
  Future<List<NuiSummary>> listNuis() async => const [];
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Service implements NuiTranscriptionService {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
  void Function()? onStep;
  @override
  Future<bool> isTurboModelStaged() async => false;
  @override
  Future<String> transcribeCycle({
    required String cycleDirPath,
    required String audioPath,
    required String audioFormat,
    int? threads,
  }) async {
    onStep?.call();
    return 'text';
  }
}

class _Redetector implements CycleRedetector {
  @override
  Future<String?> redetect(RecordedCycle cycle, String transcript) async =>
      null;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late _Api api;
  late CaptureService service;
  late ProcessingKeeper keeper;
  late Directory tmp;

  setUp(() {
    CaptureService.processingActive = false;
    api = _Api();
    service = CaptureService(api: api);
    keeper = ProcessingKeeper(service: service);
    tmp = Directory.systemTemp.createTempSync('keeper');
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  test('the service starts with dataSync on the first lease and stops on the '
      'last release', () async {
    await keeper.acquire('Checking the recording (1 of 2)');
    await keeper.acquire('Transcribing the recording');
    expect(api.starts, [
      [ForegroundServiceTypes.dataSync]
    ]);
    expect(api.running, isTrue);

    await keeper.release();
    expect(api.running, isTrue, reason: 'one lease is still held');
    await keeper.release();
    expect(api.running, isFalse);
  });

  test('capture takes the service over and the later release leaves it',
      () async {
    await keeper.acquire('x');
    expect(api.starts.single, [ForegroundServiceTypes.dataSync]);

    await service.start();

    expect(api.starts.last, [ForegroundServiceTypes.microphone]);
    expect(api.running, isTrue);
    final stopsBefore = api.stops;
    await keeper.release();
    expect(api.stops, stopsBefore, reason: 'capture own service stays');
    expect(api.running, isTrue);
  });

  test('off Android leases are counted and no service is involved', () async {
    final keeper =
        ProcessingKeeper(service: CaptureService(android: false));
    await keeper.acquire('Transcribing');
    await keeper.acquire('Transcribing');
    expect(keeper.leases, 2);
    await keeper.release();
    await keeper.release();
    expect(keeper.leases, 0);
    expect(CaptureService.processingActive, false);
  });

  test('no processing service starts while capture runs', () async {
    await service.start();
    await keeper.acquire('x');
    expect(api.starts, hasLength(1));
    await keeper.release();
    expect(api.running, isTrue);
  });

  group('review pass', () {
    RecordedCycleRef ref(String stamp) {
      final dir = Directory('${tmp.path}/$stamp-clean')
        ..createSync(recursive: true);
      File('${dir.path}/audio.wav').writeAsBytesSync([0]);
      return RecordedCycleRef(
        sessionName: '20260115T190000Z',
        cycleName: '$stamp-clean',
        stamp: stamp,
        outcome: 'clean',
        dirPath: dir.path,
      );
    }

    Future<RecordedCycle> read(RecordedCycleRef r) async => RecordedCycle(
          ref: r,
          windowStart: r.windowEndFromName,
          windowEnd: r.windowEndFromName,
          outcome: r.outcome,
          detectedSpeech: const Duration(seconds: 9),
          gateReason: null,
          difficulty: null,
          transcript: '',
          audioPath: '${r.dirPath}/audio.wav',
          audioFormat: EncodeResult.formatWav,
        );

    PendingReviewRunner build(_Service svc, List<RecordedCycleRef> refs) {
      final r = PendingReviewRunner(
        reader: _EmptyReader(),
        service: svc,
        cycleLister: () async => refs,
        cycleReader: read,
        redetector: _Redetector(),
        keeper: keeper,
      );
      addTearDown(r.dispose);
      return r;
    }

    final since = DateTime.utc(2026, 1, 15, 19);

    test('the service runs during the pass and stops after it', () async {
      final svc = _Service();
      final runner =
          build(svc, [ref('20260115T190130Z'), ref('20260115T190230Z')]);
      var runningDuring = false;
      svc.onStep = () => runningDuring = api.running;

      await runner.runPending(since: since);

      expect(runningDuring, isTrue);
      expect(api.starts, hasLength(1));
      expect(api.texts.first, 'Checking the recording (1 of 2)');
      expect(api.texts, contains('Checking the recording (2 of 2)'));
      expect(api.running, isFalse);
      expect(keeper.leases, 0);
    });

    test('a pass with nothing to do starts no service', () async {
      await build(_Service(), const []).runPending(since: since);
      expect(api.starts, isEmpty);
    });

    test('the pass yields to a new capture, which takes the service',
        () async {
      final svc = _Service();
      final runner =
          build(svc, [ref('20260115T190130Z'), ref('20260115T190230Z')]);
      var capturing = false;
      runner.captureActive = () => capturing;
      svc.onStep = () {
        capturing = true;
        service.start(); // capture begins during the first step
      };

      await runner.runPending(since: since);
      await Future<void>.delayed(Duration.zero);

      expect(keeper.leases, 0, reason: 'the lease ended on the yield');
      expect(api.starts.last, [ForegroundServiceTypes.microphone]);
      expect(api.running, isTrue, reason: "capture's service keeps running");
    });
  });

  group('orphan service', () {
    test('a service running with no lease and no capture is stopped',
        () async {
      api.running = true;
      expect(await keeper.stopOrphan(), isTrue);
      expect(api.running, isFalse);
    });

    test('nothing running: nothing stopped', () async {
      expect(await keeper.stopOrphan(), isFalse);
      expect(api.stops, 0);
    });

    test('a held lease keeps the service', () async {
      await keeper.acquire('x');
      expect(await keeper.stopOrphan(), isFalse);
      expect(api.running, isTrue);
    });

    test('a resumed pass adopts the surviving service and ends it', () async {
      api.running = true;
      await keeper.acquire('x', adoptRunning: true);
      expect(api.running, isTrue);
      await keeper.release();
      expect(api.running, isFalse);
    });
  });
}
