import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:timezone/data/latest_10y.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;

/// Tap payload of the daily turn-on reminder: opens the app, nothing more.
const String reminderPayload = 'reminder';

/// Tap payload of the hints-ready notification: also selects Insights.
const String hintsPayload = 'hints';

/// The seam to the notification plugin. [ReminderService] holds the
/// logic; tests swap this for a fake.
abstract interface class ReminderNotifier {
  /// Sets up channels and the tap callback. Called once per app run.
  Future<void> init({required void Function(String? payload) onTap});

  /// Payload of the notification whose tap launched the app, else null.
  Future<String?> launchPayload();

  /// Asks for the notification permission; true when granted.
  Future<bool> requestPermission();

  /// Whether notifications can be shown right now.
  Future<bool> enabled();

  /// (Re)schedules the one daily reminder at [hour]:[minute] local time.
  Future<void> scheduleDaily(int hour, int minute);

  /// Cancels the daily reminder; a no-op when none is scheduled.
  Future<void> cancelDaily();

  /// Shows the hints-ready notification now.
  Future<void> showHintsReady();
}

/// A zone fixed at [offset], named `GMT+hh:mm` because the plugin hands
/// the name to Java's `ZoneId.of`, which reads that form.
@visibleForTesting
tz.Location fixedOffsetZone(Duration offset) {
  final m = offset.inMinutes.abs();
  String two(int v) => v.toString().padLeft(2, '0');
  final name =
      'GMT${offset.isNegative ? '-' : '+'}${two(m ~/ 60)}:${two(m % 60)}';
  return tz.Location(name, [tz.minTime], [0],
      [tz.TimeZone(offset, isDst: false, abbreviation: name)]);
}

/// [ReminderNotifier] on `flutter_local_notifications`.
/// Channel and notification ids stay clear of the capture service's
/// `conversationfit_capture` channel.
class PluginReminderNotifier implements ReminderNotifier {
  static const _reminderId = 1;
  static const _hintsId = 2;
  static const _tzChannel =
      MethodChannel('org.openlabs.conversationfit/timezone');

  final FlutterLocalNotificationsPlugin _plugin =
      FlutterLocalNotificationsPlugin();

  AndroidFlutterLocalNotificationsPlugin? get _android =>
      _plugin.resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin>();

  static const _reminderDetails = NotificationDetails(
    android: AndroidNotificationDetails(
      'conversationfit_reminder',
      'Recording reminder',
      channelDescription: 'Daily reminder to start recording.',
    ),
  );

  static const _hintsDetails = NotificationDetails(
    android: AndroidNotificationDetails(
      'conversationfit_hints',
      'Optimization hints',
      channelDescription: 'Tells you once when hints are ready.',
    ),
  );

  @override
  Future<void> init({required void Function(String? payload) onTap}) async {
    tzdata.initializeTimeZones();
    // The device zone id, so the daily repeat follows local time across
    // DST; a missing or unknown id falls back to the device's current
    // offset.
    final offsetZone = fixedOffsetZone(DateTime.now().timeZoneOffset);
    try {
      final id = await _tzChannel.invokeMethod<String>('localTimeZoneId');
      tz.setLocalLocation(id == null ? offsetZone : tz.getLocation(id));
    } catch (_) {
      tz.setLocalLocation(offsetZone);
    }
    await _plugin.initialize(
      settings: const InitializationSettings(
        android: AndroidInitializationSettings('@mipmap/ic_launcher'),
      ),
      onDidReceiveNotificationResponse: (r) => onTap(r.payload),
    );
  }

  @override
  Future<String?> launchPayload() async {
    final details = await _plugin.getNotificationAppLaunchDetails();
    if (details == null || !details.didNotificationLaunchApp) return null;
    return details.notificationResponse?.payload;
  }

  @override
  Future<bool> requestPermission() async =>
      await _android?.requestNotificationsPermission() ?? false;

  @override
  Future<bool> enabled() async =>
      await _android?.areNotificationsEnabled() ?? false;

  @override
  Future<void> scheduleDaily(int hour, int minute) async {
    final at = nextDailyAt(tz.TZDateTime.now(tz.local), hour, minute);
    await _plugin.zonedSchedule(
      id: _reminderId,
      title: 'Start recording with ConversationFit?',
      scheduledDate: at,
      notificationDetails: _reminderDetails,
      androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
      matchDateTimeComponents: DateTimeComponents.time,
      payload: reminderPayload,
    );
  }

  @override
  Future<void> cancelDaily() => _plugin.cancel(id: _reminderId);

  @override
  Future<void> showHintsReady() => _plugin.show(
        id: _hintsId,
        title: 'Optimization hints ready: open Insights',
        notificationDetails: _hintsDetails,
        payload: hintsPayload,
      );
}

/// The first [hour]:[minute] wall-clock time in [now]'s zone after [now]:
/// today, or tomorrow by the calendar, so a daylight saving change
/// overnight keeps the time of day.
tz.TZDateTime nextDailyAt(tz.TZDateTime now, int hour, int minute) {
  final today =
      tz.TZDateTime(now.location, now.year, now.month, now.day, hour, minute);
  if (today.isAfter(now)) return today;
  return tz.TZDateTime(
      now.location, now.year, now.month, now.day + 1, hour, minute);
}
