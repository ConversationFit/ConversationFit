import 'dart:async';

import 'package:conversationfit/features/reminders/reminder_notifier.dart';

/// Records every call; permission and enabled answers are settable.
class FakeReminderNotifier implements ReminderNotifier {
  bool grant = true;
  bool isEnabled = true;

  /// False models a granted permission with the app's notifications
  /// switched off in system settings.
  bool enableOnGrant = true;
  String? launch;
  void Function(String? payload)? onTap;
  final calls = <String>[];
  int hintsShown = 0;

  @override
  Future<void> init({required void Function(String? payload) onTap}) async {
    this.onTap = onTap;
    calls.add('init');
  }

  @override
  Future<String?> launchPayload() async => launch;

  /// When set, a permission request waits for it, like a system dialog
  /// the user has not answered yet.
  Completer<void>? holdRequest;

  @override
  Future<bool> requestPermission() async {
    calls.add('request');
    await holdRequest?.future;
    if (grant && enableOnGrant) isEnabled = true;
    return grant;
  }

  @override
  Future<bool> enabled() async => isEnabled;

  /// True makes scheduling throw, as the plugin does after a failed init.
  bool failSchedule = false;

  @override
  Future<void> scheduleDaily(int hour, int minute) async {
    if (failSchedule) throw StateError('plugin not initialised');
    calls.add('schedule $hour:$minute');
  }

  @override
  Future<void> cancelDaily() async => calls.add('cancel');

  @override
  Future<void> showHintsReady() async => hintsShown++;
}
