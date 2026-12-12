import 'package:conversationfit/features/audio_capture/capture_service.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeForegroundTaskApi implements ForegroundTaskApi {
  int initCount = 0;
  int startCount = 0;
  int stopCount = 0;
  String? lastTitle;
  String? lastText;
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
    lastTitle = notificationTitle;
    lastText = notificationText;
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

void main() {
  group('CaptureService', () {
    test('init is idempotent (init only called once even on repeat)',
        () async {
      final fake = _FakeForegroundTaskApi();
      final svc = CaptureService(api: fake);
      await svc.init();
      await svc.init();
      await svc.init();
      expect(fake.initCount, 1);
    });

    test('start passes the listening title + tap-back text', () async {
      final fake = _FakeForegroundTaskApi();
      final svc = CaptureService(api: fake);
      await svc.start();
      expect(fake.startCount, 1);
      expect(fake.lastTitle, 'ConversationFit is listening');
      expect(fake.lastText, 'Tap to return to the app');
      expect(await svc.isRunning(), true);
    });

    test('start respects caller-supplied overrides', () async {
      final fake = _FakeForegroundTaskApi();
      final svc = CaptureService(api: fake);
      await svc.start(title: 'X', text: 'Y');
      expect(fake.lastTitle, 'X');
      expect(fake.lastText, 'Y');
    });

    test('stop tears down the service', () async {
      final fake = _FakeForegroundTaskApi();
      final svc = CaptureService(api: fake);
      await svc.start();
      expect(await svc.isRunning(), true);
      await svc.stop();
      expect(fake.stopCount, 1);
      expect(await svc.isRunning(), false);
    });
  });

  group('CaptureService off Android', () {
    test('runs no service and every request succeeds', () async {
      final svc = CaptureService(android: false);
      await svc.init();
      expect(await svc.start(), isA<ServiceRequestSuccess>());
      expect(await svc.isRunning(), false);
      expect(await svc.stop(), isA<ServiceRequestSuccess>());
    });

    test('processing start and stop raise nothing', () async {
      final svc = CaptureService(android: false);
      expect(await svc.startProcessing(text: 'Transcribing'), true);
      await svc.stopProcessing();
      expect(CaptureService.processingActive, false);
    });

    test('a passed api wins over the platform default', () async {
      final fake = _FakeForegroundTaskApi();
      final svc = CaptureService(api: fake, android: false);
      await svc.start();
      expect(await svc.isRunning(), true);
    });
  });

  test('captureNotificationTitle exact wording matches spec', () {
    // Spec audio-capture Requirement 3 scenario: the system tray must show
    // the literal "ConversationFit is listening". Lock the constant so a
    // typo can't slip past code review.
    expect(captureNotificationTitle, 'ConversationFit is listening');
  });
}
