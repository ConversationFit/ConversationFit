import 'dart:io';

import 'package:path_provider/path_provider.dart';

import '../settings/app_settings.dart';
import '../settings/feature_flags.dart';
import 'reminder_notifier.dart';

/// User-labelled events (manual flags, `source = user`) after which the
/// Overview profile is worth a look.
const int hintsReadyMinUserLabels = 10;

/// Reminder logic over a [ReminderNotifier]: the daily
/// turn-on reminder and the once-only hints-ready notification.
class ReminderService {
  final ReminderNotifier _notifier;
  final Future<Directory> Function() _supportDirResolver;

  /// Build-time flags, defaulted to the central consts; tests flip them.
  final bool turnOn;
  final bool hintsReady;

  ReminderService({
    required ReminderNotifier notifier,
    Future<Directory> Function()? supportDirResolver,
    this.turnOn = FeatureFlags.reminderTurnOn,
    this.hintsReady = FeatureFlags.reminderHintsReady,
  })  : _notifier = notifier,
        _supportDirResolver =
            supportDirResolver ?? getApplicationSupportDirectory;

  /// Inits the notifier, routes a hints tap (live, or the one that
  /// launched the app) to [onOpenOverview], and applies the schedule.
  Future<void> start({
    required AppSettings settings,
    required void Function() onOpenOverview,
  }) async {
    await _notifier.init(onTap: (payload) {
      if (payload == hintsPayload) onOpenOverview();
    });
    if (await _notifier.launchPayload() == hintsPayload) onOpenOverview();
    await applySchedule(settings);
  }

  /// Schedules the daily reminder when on, cancels it otherwise. The flag
  /// off cancels too, so no reminder fires that the app cannot turn off.
  Future<void> applySchedule(AppSettings s) {
    if (!turnOn || !s.dailyReminderEnabled) return _notifier.cancelDaily();
    return _notifier.scheduleDaily(
        s.dailyReminderMinutes ~/ 60, s.dailyReminderMinutes % 60);
  }

  /// Asks for the notification permission. A request that does not answer
  /// granted is checked again against whether notifications are enabled:
  /// the plugin can answer false or null after the user taps Allow.
  Future<bool> requestPermission() async {
    if (await _notifier.requestPermission()) return true;
    return _notifier.enabled();
  }

  /// Whether notifications are enabled for the app now, without asking;
  /// read when the app returns from the
  /// phone settings.
  Future<bool> notificationsEnabled() => _notifier.enabled();

  /// Shows the hints-ready notification the first time [userLabelled]
  /// reaches [hintsReadyMinUserLabels]; returns whether it was shown.
  ///
  /// A count below the threshold deletes the marker: the count only falls
  /// through a data wipe, so this is the re-arm. It runs even with the
  /// setting off. A notification that could not be shown is not marked.
  Future<bool> checkHintsReady({
    required int userLabelled,
    required AppSettings settings,
  }) async {
    if (!hintsReady) return false;
    final marker = File('${(await _supportDirResolver()).path}/'
        'hints_ready_notified');
    if (userLabelled < hintsReadyMinUserLabels) {
      if (await marker.exists()) await marker.delete();
      return false;
    }
    if (!settings.hintsReadyNotificationEnabled) return false;
    if (await marker.exists()) return false;
    // Enabled is read again after the request: a granted permission with
    // the app's notifications switched off would drop the notification.
    if (!await _notifier.enabled()) {
      await _notifier.requestPermission();
      if (!await _notifier.enabled()) return false;
    }
    await _notifier.showHintsReady();
    await marker.create(recursive: true);
    return true;
  }
}
