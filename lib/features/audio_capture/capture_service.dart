import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_foreground_task/flutter_foreground_task.dart';

/// User-visible title for the persistent foreground-service notification.
/// Spec audio-capture Requirement 3 scenario: "Foreground notification
/// visible during capture" — the exact label, surfaced to the user, must
/// match the wording the user trusts.
const String captureNotificationTitle = 'ConversationFit is listening';
const String captureNotificationText = 'Tap to return to the app';

/// Notification title while the after-stop pass or an on-demand transcription
/// keeps the process in the foreground.
const String processingNotificationTitle = 'ConversationFit is working';

const int _captureServiceId = 26021; // arbitrary stable id, unused elsewhere

/// Entry point for the foreground-task isolate. Required by
/// flutter_foreground_task to run a TaskHandler inside the service.
@pragma('vm:entry-point')
void captureForegroundEntry() {
  FlutterForegroundTask.setTaskHandler(_CaptureTaskHandler());
}

class _CaptureTaskHandler extends TaskHandler {
  @override
  Future<void> onStart(DateTime timestamp, TaskStarter starter) async {}

  @override
  void onRepeatEvent(DateTime timestamp) {}

  @override
  Future<void> onDestroy(DateTime timestamp, bool isTimeout) async {}
}

/// Thin Dart-side wrapper around [FlutterForegroundTask] for the
/// audio-capture pipeline. Owns the notification title/text, the service
/// id, and the lifecycle. The mic capture itself stays in [MicRecorder];
/// this class only keeps the OS from killing the process.
class CaptureService {
  /// Test seam — when null, calls go to the real plugin.
  final ForegroundTaskApi _api;

  bool _initialised = false;

  /// [android] defaults to the running platform. Off Android there is no
  /// foreground service: iOS keeps the process alive through the active
  /// audio session in background mode `audio`, so every service call is a
  /// no-op that reports success.
  CaptureService({ForegroundTaskApi? api, bool? android})
      : _api = api ??
            ((android ?? Platform.isAndroid)
                ? const _RealForegroundTaskApi()
                : const NoForegroundServiceApi());

  /// One-time init of the notification channel + task options. Idempotent.
  Future<void> init() async {
    if (_initialised) return;
    await _api.init(
      androidNotificationOptions: AndroidNotificationOptions(
        channelId: 'conversationfit_capture',
        channelName: 'Recording status',
        channelDescription:
            'Shown while ConversationFit is recording.',
        channelImportance: NotificationChannelImportance.LOW,
        priority: NotificationPriority.LOW,
      ),
      iosNotificationOptions: const IOSNotificationOptions(
        showNotification: true,
        playSound: false,
      ),
      foregroundTaskOptions: ForegroundTaskOptions(
        eventAction: ForegroundTaskEventAction.nothing(),
        autoRunOnBoot: false,
        autoRunOnMyPackageReplaced: false,
        allowWakeLock: true,
        allowWifiLock: false,
      ),
    );
    _initialised = true;
  }

  /// Whether the running service, if any, is the processing one started by
  /// [startProcessing].
  /// Process-wide, because the plugin's service is: the engine's instance and
  /// the keeper's instance talk to the same one.
  static bool processingActive = false;

  /// Start the foreground service with the "ConversationFit is listening"
  /// notification. Safe to call when already running — the underlying
  /// plugin no-ops in that case. A processing service left running by the
  /// after-stop pass is stopped first: capture's own service takes over, with
  /// the microphone type.
  Future<ServiceRequestResult> start({
    String title = captureNotificationTitle,
    String text = captureNotificationText,
  }) async {
    if (processingActive) {
      processingActive = false;
      try {
        await _api.stopService();
      } catch (e) {
        debugPrint('CaptureService: processing service not stopped: $e');
      }
    }
    return _startTyped(title, text, const [ForegroundServiceTypes.microphone]);
  }

  /// Starts the foreground service for transcription work after capture
  /// (type dataSync), so the OS keeps the process on the big cores with the
  /// screen off. Does nothing when a service already runs (capture's own
  /// covers it). Returns whether this call started it. Never throws.
  ///
  /// With [adoptRunning] a service that already runs (capture's, at stop) is
  /// ADOPTED instead of left alone: it keeps running without a stop/start gap
  /// and becomes the processing service, so [stopProcessing] ends it and its
  /// notification is relabelled. The plugin cannot change the service type of
  /// a running service (flutter_foreground_task 9.2.2 fixes the types at
  /// `startService`), so the adopted service keeps its microphone type; the
  /// microphone itself is released by the recorder, not by the service.
  Future<bool> startProcessing({
    String title = processingNotificationTitle,
    required String text,
    bool adoptRunning = false,
  }) async {
    try {
      if (await _api.isRunningService()) {
        if (!adoptRunning) return false;
        processingActive = true;
        await _updateNotification(title, text);
        return true;
      }
      final result = await _startTyped(
          title, text, const [ForegroundServiceTypes.dataSync]);
      final ok = result is ServiceRequestSuccess;
      processingActive = ok;
      return ok;
    } catch (e) {
      debugPrint('CaptureService: processing service not started: $e');
      return false;
    }
  }

  /// Stops the processing service, but only while it is still the processing
  /// one: after a handover to capture this does nothing.
  Future<void> stopProcessing() async {
    if (!processingActive) return;
    processingActive = false;
    try {
      await _api.stopService();
    } catch (e) {
      debugPrint('CaptureService: processing service not stopped: $e');
    }
  }

  Future<ServiceRequestResult> _startTyped(
      String title, String text, List<ForegroundServiceTypes> types) {
    final api = _api;
    if (api is ServiceTypeStarter) {
      return (api as ServiceTypeStarter).startServiceTyped(
        serviceId: _captureServiceId,
        notificationTitle: title,
        notificationText: text,
        callback: captureForegroundEntry,
        serviceTypes: types,
      );
    }
    return api.startService(
      serviceId: _captureServiceId,
      notificationTitle: title,
      notificationText: text,
      callback: captureForegroundEntry,
    );
  }

  Future<void> _updateNotification(String title, String text) async {
    final api = _api;
    try {
      if (api is NotificationTitleUpdater) {
        await (api as NotificationTitleUpdater).updateNotification(title, text);
      } else {
        await updateText(text);
      }
    } catch (e) {
      debugPrint('CaptureService: notification not updated: $e');
    }
  }

  /// Replaces the notification text, for the microphone in use. A no-op on an
  /// API without the capability.
  Future<void> updateText(String text) async {
    final api = _api;
    if (api is! NotificationTextUpdater) return;
    try {
      await (api as NotificationTextUpdater).updateText(text);
    } catch (e) {
      debugPrint('CaptureService: notification text not updated: $e');
    }
  }

  /// Stop the foreground service and remove the tray notification.
  Future<ServiceRequestResult> stop() => _api.stopService();

  /// Whether the service is currently running.
  Future<bool> isRunning() => _api.isRunningService();
}

/// Test seam for [CaptureService]: the small set of plugin calls we use.
/// Production binding is [_RealForegroundTaskApi]; tests pass a fake.
abstract class ForegroundTaskApi {
  Future<void> init({
    required AndroidNotificationOptions androidNotificationOptions,
    required IOSNotificationOptions iosNotificationOptions,
    required ForegroundTaskOptions foregroundTaskOptions,
  });
  Future<ServiceRequestResult> startService({
    required int serviceId,
    required String notificationTitle,
    required String notificationText,
    required Function callback,
  });
  Future<ServiceRequestResult> stopService();
  Future<bool> isRunningService();
}

/// The [ForegroundTaskApi] off Android: no service, nothing runs, every
/// request succeeds.
class NoForegroundServiceApi implements ForegroundTaskApi {
  const NoForegroundServiceApi();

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
      const ServiceRequestSuccess();

  @override
  Future<ServiceRequestResult> stopService() async =>
      const ServiceRequestSuccess();

  @override
  Future<bool> isRunningService() async => false;
}

/// Capability a [ForegroundTaskApi] may expose: replacing the notification
/// text of the running service. Checked with `is`, so existing fakes need
/// nothing new.
abstract class NotificationTextUpdater {
  Future<void> updateText(String text);
}

/// Capability a [ForegroundTaskApi] may expose: replacing title and text of
/// the running service's notification in one update, so an adopted capture
/// service stops saying it is listening. Checked with `is`.
abstract class NotificationTitleUpdater {
  Future<void> updateNotification(String title, String text);
}

/// Capability a [ForegroundTaskApi] may expose: starting the service with
/// explicit foreground service types (microphone for capture, dataSync for
/// processing). Checked with `is`, so existing fakes need nothing new.
abstract class ServiceTypeStarter {
  Future<ServiceRequestResult> startServiceTyped({
    required int serviceId,
    required String notificationTitle,
    required String notificationText,
    required Function callback,
    required List<ForegroundServiceTypes> serviceTypes,
  });
}

class _RealForegroundTaskApi
    implements
        ForegroundTaskApi,
        NotificationTextUpdater,
        NotificationTitleUpdater,
        ServiceTypeStarter {
  const _RealForegroundTaskApi();

  @override
  Future<ServiceRequestResult> startServiceTyped({
    required int serviceId,
    required String notificationTitle,
    required String notificationText,
    required Function callback,
    required List<ForegroundServiceTypes> serviceTypes,
  }) {
    return FlutterForegroundTask.startService(
      serviceId: serviceId,
      serviceTypes: serviceTypes,
      notificationTitle: notificationTitle,
      notificationText: notificationText,
      callback: callback,
    );
  }

  @override
  Future<void> updateNotification(String title, String text) async {
    if (!await FlutterForegroundTask.isRunningService) return;
    await FlutterForegroundTask.updateService(
        notificationTitle: title, notificationText: text);
  }

  @override
  Future<void> updateText(String text) async {
    if (!await FlutterForegroundTask.isRunningService) return;
    await FlutterForegroundTask.updateService(notificationText: text);
  }

  @override
  Future<void> init({
    required AndroidNotificationOptions androidNotificationOptions,
    required IOSNotificationOptions iosNotificationOptions,
    required ForegroundTaskOptions foregroundTaskOptions,
  }) async {
    FlutterForegroundTask.init(
      androidNotificationOptions: androidNotificationOptions,
      iosNotificationOptions: iosNotificationOptions,
      foregroundTaskOptions: foregroundTaskOptions,
    );
  }

  @override
  Future<ServiceRequestResult> startService({
    required int serviceId,
    required String notificationTitle,
    required String notificationText,
    required Function callback,
  }) {
    return FlutterForegroundTask.startService(
      serviceId: serviceId,
      notificationTitle: notificationTitle,
      notificationText: notificationText,
      callback: callback,
    );
  }

  @override
  Future<ServiceRequestResult> stopService() =>
      FlutterForegroundTask.stopService();

  @override
  Future<bool> isRunningService() => FlutterForegroundTask.isRunningService;
}
