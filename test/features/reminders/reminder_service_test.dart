import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:conversationfit/features/reminders/reminder_notifier.dart';
import 'package:conversationfit/features/reminders/reminder_service.dart';
import 'package:conversationfit/features/settings/app_settings.dart';
import 'package:conversationfit/features/settings/settings_service.dart';

import 'fake_reminder_notifier.dart';

void main() {
  late Directory tmp;
  late FakeReminderNotifier notifier;
  late ReminderService service;
  const defaults = AppSettings();

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('reminder_test');
    notifier = FakeReminderNotifier();
    service = ReminderService(
        notifier: notifier,
        supportDirResolver: () async => tmp,
        hintsReady: true);
  });

  tearDown(() => tmp.deleteSync(recursive: true));

  group('daily reminder', () {
    test('off by default: start cancels, schedules nothing', () async {
      await service.start(settings: defaults, onOpenOverview: () {});
      expect(notifier.calls, ['init', 'cancel']);
    });

    test('on schedules at the set time', () async {
      await service.applySchedule(defaults.copyWith(
          dailyReminderEnabled: true, dailyReminderMinutes: 7 * 60 + 30));
      expect(notifier.calls, ['schedule 7:30']);
    });

    test('flag off cancels even when the setting is on', () async {
      final off = ReminderService(
          notifier: notifier,
          supportDirResolver: () async => tmp,
          turnOn: false);
      await off.applySchedule(defaults.copyWith(dailyReminderEnabled: true));
      expect(notifier.calls, ['cancel']);
    });
  });

  group('tap routing', () {
    test('a hints tap opens Overview, a reminder tap does not', () async {
      var opened = 0;
      await service.start(settings: defaults, onOpenOverview: () => opened++);
      notifier.onTap!(reminderPayload);
      expect(opened, 0);
      notifier.onTap!(hintsPayload);
      expect(opened, 1);
    });

    test('a hints tap that launched the app opens Overview', () async {
      notifier.launch = hintsPayload;
      var opened = 0;
      await service.start(settings: defaults, onOpenOverview: () => opened++);
      expect(opened, 1);
    });
  });

  group('hints ready', () {
    Future<bool> check(int n, [AppSettings s = defaults]) =>
        service.checkHintsReady(userLabelled: n, settings: s);

    test('fires once at the threshold', () async {
      expect(await check(hintsReadyMinUserLabels - 1), isFalse);
      expect(await check(hintsReadyMinUserLabels), isTrue);
      expect(await check(hintsReadyMinUserLabels + 2), isFalse);
      expect(notifier.hintsShown, 1);
    });

    test('the fact survives a new service instance', () async {
      await check(hintsReadyMinUserLabels);
      final again = ReminderService(
          notifier: notifier,
        supportDirResolver: () async => tmp,
        hintsReady: true);
      expect(
          await again.checkHintsReady(
              userLabelled: 20, settings: defaults),
          isFalse);
      expect(notifier.hintsShown, 1);
    });

    test('re-arms after the count drops (a wipe)', () async {
      await check(hintsReadyMinUserLabels);
      await check(0);
      expect(await check(hintsReadyMinUserLabels), isTrue);
      expect(notifier.hintsShown, 2);
    });

    test('setting off never shows, but a wipe still re-arms', () async {
      await check(hintsReadyMinUserLabels);
      final off = defaults.copyWith(hintsReadyNotificationEnabled: false);
      await check(0, off);
      expect(await check(hintsReadyMinUserLabels, off), isFalse);
      expect(await check(hintsReadyMinUserLabels), isTrue);
      expect(notifier.hintsShown, 2);
    });

    test('a request answering false reads enabled before refusing',
        () async {
      notifier
        ..grant = false
        ..isEnabled = true;
      expect(await service.requestPermission(), isTrue);
      notifier.isEnabled = false;
      expect(await service.requestPermission(), isFalse);
    });

    test('not marked when the permission is refused', () async {
      notifier
        ..isEnabled = false
        ..grant = false;
      expect(await check(hintsReadyMinUserLabels), isFalse);
      expect(notifier.calls, ['request']);
      notifier.grant = true;
      expect(await check(hintsReadyMinUserLabels), isTrue);
      expect(notifier.hintsShown, 1);
    });

    test('not marked when granted but switched off for the app', () async {
      notifier
        ..isEnabled = false
        ..enableOnGrant = false;
      expect(await check(hintsReadyMinUserLabels), isFalse);
      expect(notifier.hintsShown, 0);
      notifier.enableOnGrant = true;
      expect(await check(hintsReadyMinUserLabels), isTrue);
      expect(notifier.hintsShown, 1);
    });

    test('flag off: no check at all', () async {
      final off = ReminderService(
          notifier: notifier,
          supportDirResolver: () async => tmp,
          hintsReady: false);
      expect(
          await off.checkHintsReady(userLabelled: 50, settings: defaults),
          isFalse);
      expect(notifier.hintsShown, 0);
    });
  });

  group('settings keys', () {
    late SettingsService settings;
    setUp(() =>
        settings = SettingsService(supportDirResolver: () async => tmp));

    test('defaults: reminder off at 09:00, hints on', () async {
      final s = await settings.load();
      expect(s.dailyReminderEnabled, isFalse);
      expect(s.dailyReminderMinutes, 540);
      expect(s.hintsReadyNotificationEnabled, isTrue);
    });

    test('round trip', () async {
      await settings.update((c) => c.copyWith(
          dailyReminderEnabled: true,
          dailyReminderMinutes: 1439,
          hintsReadyNotificationEnabled: false));
      final s = await settings.load();
      expect(s.dailyReminderEnabled, isTrue);
      expect(s.dailyReminderMinutes, 1439);
      expect(s.hintsReadyNotificationEnabled, isFalse);
    });

    test('out-of-range time is rejected and sanitized', () async {
      final r =
          await settings.update((c) => c.copyWith(dailyReminderMinutes: 1440));
      expect(r.ok, isFalse);
      expect(r.error, contains('00:00'));
      File('${tmp.path}/settings.json')
          .writeAsStringSync(jsonEncode({'dailyReminderMinutes': -5}));
      expect((await settings.load()).dailyReminderMinutes, 540);
    });
  });
}
