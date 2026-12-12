import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:conversationfit/features/nuis/session_recorder.dart';
import 'package:conversationfit/features/reminders/reminder_notifier.dart';
import 'package:conversationfit/features/reminders/reminder_service.dart';
import 'package:conversationfit/features/settings/app_settings.dart';
import 'package:conversationfit/features/settings/settings_service.dart';
import 'package:conversationfit/main.dart';
import 'package:conversationfit/ui/settings_screen.dart';

import '../features/reminders/fake_reminder_notifier.dart';

/// Real dart:io awaits need real time (see settings_screen_test.dart).
Future<void> settle(WidgetTester tester) async {
  await tester
      .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 150)));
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

void main() {
  late Directory tmp;
  late SettingsService settings;
  late FakeReminderNotifier notifier;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('reminders_ui_test');
    settings = SettingsService(supportDirResolver: () async => tmp);
    notifier = FakeReminderNotifier();
  });

  tearDown(() => tmp.deleteSync(recursive: true));

  ReminderService reminders({bool turnOn = true, bool hintsReady = true}) =>
      ReminderService(
        notifier: notifier,
        supportDirResolver: () async => tmp,
        turnOn: turnOn,
        hintsReady: hintsReady,
      );

  /// Sync read: an async load awaited from the test body can stall in the
  /// fake-async zone. No file yet reads as defaults.
  AppSettings stored() {
    final f = File('${tmp.path}/settings.json');
    if (!f.existsSync()) return const AppSettings();
    return AppSettings.fromJson(
        jsonDecode(f.readAsStringSync()) as Map<String, dynamic>);
  }

  Finder byKey(String key) => find.byKey(Key(key));

  Future<void> pumpSettings(WidgetTester tester, ReminderService r,
      {Future<void> Function()? openPhoneSettings}) async {
    tester.view.physicalSize = const Size(800, 3600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(MaterialApp(
      home: SettingsScreen(
        service: settings,
        sessionRecorder: SessionRecorder(supportDirResolver: () async => tmp),
        reminders: r,
        onOpenPhoneSettings: openPhoneSettings ?? () async {},
      ),
    ));
    await settle(tester);
  }

  /// The app goes to the background and comes back, on the real event
  /// loop so the settings write it may start lands.
  Future<void> resume(WidgetTester tester) async {
    await tester.runAsync(() async {
      // Every step, as the platform reports them: the text fields in
      // Advanced listen too and assert a valid order.
      for (final state in const [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    await settle(tester);
  }

  bool switchValue(WidgetTester tester, String key) =>
      tester.widget<SwitchListTile>(find.byKey(Key(key))).value;

  group('Settings Reminders section', () {
    testWidgets('defaults: reminder off without a time row, hints on',
        (tester) async {
      await pumpSettings(tester, reminders());
      expect(find.text('Reminders'), findsOneWidget);
      expect(find.text('Daily reminder to start recording'), findsOneWidget);
      // What it does and does not do.
      expect(find.text('Notification only.'),
          findsOneWidget);
      expect(switchValue(tester, 'reminder-daily-switch'), isFalse);
      // The time row shows only while the reminder is on.
      expect(byKey('reminder-time'), findsNothing);
      expect(find.text('Notify when hints are ready'), findsOneWidget);
      expect(switchValue(tester, 'reminder-hints-switch'), isTrue);
    });

    testWidgets('turning on with permission schedules the reminder',
        (tester) async {
      await pumpSettings(tester, reminders());
      await tapAndSettle(tester, byKey('reminder-daily-switch'));
      expect(switchValue(tester, 'reminder-daily-switch'), isTrue);
      expect(notifier.calls, ['request', 'schedule 9:0']);
      expect(stored().dailyReminderEnabled, isTrue);
      // The time as the row's subtitle, always 24-hour.
      expect(tester.widget<Text>(byKey('reminder-time-value')).data,
          'Every day at 09:00');
      // A clock icon says the row opens a time picker.
      expect(
          (tester.widget<ListTile>(byKey('reminder-time')).trailing as Icon)
              .icon,
          Icons.schedule);

      await tapAndSettle(tester, byKey('reminder-daily-switch'));
      expect(switchValue(tester, 'reminder-daily-switch'), isFalse);
      expect(notifier.calls.last, 'cancel');
    });

    testWidgets('the time follows the device 24-hour setting',
        (tester) async {
      tester.platformDispatcher.alwaysUse24HourFormatTestValue = true;
      addTearDown(
          tester.platformDispatcher.clearAlwaysUse24HourTestValue);
      await pumpSettings(tester, reminders());
      await tapAndSettle(tester, byKey('reminder-daily-switch'));

      expect(tester.widget<Text>(byKey('reminder-time-value')).data,
          'Every day at 09:00');
    });

    // The plugin can answer false after Allow; the
    // enabled state decides, so one tap turns the reminder on.
    testWidgets('a grant the request does not report turns it on at once',
        (tester) async {
      notifier
        ..grant = false
        ..isEnabled = true;
      await pumpSettings(tester, reminders());
      await tapAndSettle(tester, byKey('reminder-daily-switch'));
      expect(switchValue(tester, 'reminder-daily-switch'), isTrue);
      expect(byKey('reminder-time'), findsOneWidget);
      expect(byKey('reminder-note'), findsNothing);
      expect(notifier.calls, ['request', 'schedule 9:0']);
      expect(stored().dailyReminderEnabled, isTrue);
    });

    testWidgets('a denied permission keeps it off and says so',
        (tester) async {
      notifier
        ..grant = false
        ..isEnabled = false;
      var opened = 0;
      await pumpSettings(tester, reminders(),
          openPhoneSettings: () async => opened++);
      await tapAndSettle(tester, byKey('reminder-daily-switch'));
      expect(switchValue(tester, 'reminder-daily-switch'), isFalse);
      expect(
          find.text('Notifications are off for ConversationFit. To get the '
              'reminder, tap Open phone settings and turn on Notifications.'),
          findsOneWidget);
      expect(notifier.calls, ['request']);
      expect(stored().dailyReminderEnabled, isFalse);
      // A choice, not an error: muted.
      expect(tester.widget<Text>(byKey('reminder-note')).style?.color,
          Theme.of(tester.element(byKey('reminder-note')))
              .colorScheme
              .onSurfaceVariant);
      // The way out once Android stops asking.
      await tester.tap(find.text('Open phone settings'));
      await tester.pump();
      expect(opened, 1);
    });

    // Back from the phone settings with
    // notifications allowed, the reminder turns on without another tap.
    testWidgets('allowing notifications in phone settings turns it on',
        (tester) async {
      notifier
        ..grant = false
        ..isEnabled = false;
      await pumpSettings(tester, reminders());
      await tapAndSettle(tester, byKey('reminder-daily-switch'));
      expect(byKey('reminder-note'), findsOneWidget);

      // Still off on return: nothing changes.
      await resume(tester);
      expect(switchValue(tester, 'reminder-daily-switch'), isFalse);
      expect(byKey('reminder-note'), findsOneWidget);

      notifier.isEnabled = true;
      await resume(tester);
      expect(switchValue(tester, 'reminder-daily-switch'), isTrue);
      expect(byKey('reminder-note'), findsNothing);
      expect(byKey('reminder-time'), findsOneWidget);
      expect(notifier.calls, ['request', 'schedule 9:0']);
      expect(stored().dailyReminderEnabled, isTrue);
      // Said, since it turned on by itself.
      expect(find.text('Reminder on: every day at 09:00.'), findsOneWidget);
    });

    // One request at a time.
    testWidgets('a request in flight disables the switch and ignores taps',
        (tester) async {
      final hold = Completer<void>();
      notifier.holdRequest = hold;
      await pumpSettings(tester, reminders());
      await tapAndSettle(tester, byKey('reminder-daily-switch'));
      expect(notifier.calls, ['request']);
      // The spinner takes the switch's place, the text stays put.
      expect(
          find.descendant(
              of: byKey('reminder-daily-switch'), matching: find.byType(Switch)),
          findsNothing);
      expect(
          find.descendant(
              of: byKey('reminder-daily-switch'),
              matching: byKey('reminder-busy')),
          findsOneWidget);
      expect(
          tester
              .getTopLeft(find.text('Daily reminder to start recording'))
              .dx,
          16);
      await tapAndSettle(tester, byKey('reminder-daily-switch'));
      expect(notifier.calls, ['request']);

      hold.complete();
      await settle(tester);
      expect(switchValue(tester, 'reminder-daily-switch'), isTrue);
      expect(byKey('reminder-busy'), findsNothing);
      expect(notifier.calls, ['request', 'schedule 9:0']);
    });

    // A denial is kept, so the reminder
    // turns on at the next open once notifications are allowed, even after
    // the app was closed.
    testWidgets('a reminder waiting for the permission survives a restart',
        (tester) async {
      notifier
        ..grant = false
        ..isEnabled = false;
      await pumpSettings(tester, reminders());
      await tapAndSettle(tester, byKey('reminder-daily-switch'));
      expect(stored().reminderAwaitingPermission, isTrue);
      expect(stored().dailyReminderEnabled, isFalse);

      // Reopened on the real event loop: reading a stored file takes real
      // I/O the fake-async zone does not let through.
      Future<void> reopen() async {
        await tester.pumpWidget(const SizedBox());
        await tester.runAsync(() async {
          await tester.pumpWidget(MaterialApp(
            home: SettingsScreen(
              service: settings,
              sessionRecorder:
                  SessionRecorder(supportDirResolver: () async => tmp),
              reminders: reminders(),
              onOpenPhoneSettings: () async {},
            ),
          ));
          await Future<void>.delayed(const Duration(milliseconds: 300));
        });
        await settle(tester);
        await settle(tester);
      }

      // Closed, then reopened while still blocked: the note is back.
      await reopen();
      expect(byKey('reminder-note'), findsOneWidget);
      expect(switchValue(tester, 'reminder-daily-switch'), isFalse);

      // Allowed in the phone settings, app reopened: it turns on.
      notifier.isEnabled = true;
      await reopen();
      expect(switchValue(tester, 'reminder-daily-switch'), isTrue);
      expect(stored().dailyReminderEnabled, isTrue);
      expect(stored().reminderAwaitingPermission, isFalse);
      expect(find.text('Reminder on: every day at 09:00.'), findsOneWidget);
    });

    testWidgets('turning the reminder off clears the waiting state',
        (tester) async {
      notifier
        ..grant = false
        ..isEnabled = false;
      await pumpSettings(tester, reminders());
      await tapAndSettle(tester, byKey('reminder-daily-switch'));
      expect(stored().reminderAwaitingPermission, isTrue);
      notifier
        ..grant = true
        ..isEnabled = true;
      await tapAndSettle(tester, byKey('reminder-daily-switch'));
      await tapAndSettle(tester, byKey('reminder-daily-switch'));
      expect(switchValue(tester, 'reminder-daily-switch'), isFalse);
      expect(stored().reminderAwaitingPermission, isFalse);
    });

    testWidgets('a resume without a blocked note changes nothing',
        (tester) async {
      await pumpSettings(tester, reminders());
      await resume(tester);
      expect(switchValue(tester, 'reminder-daily-switch'), isFalse);
      expect(notifier.calls, isEmpty);
    });

    testWidgets('the time picker is titled Reminder time', (tester) async {
      await pumpSettings(tester, reminders());
      await tapAndSettle(tester, byKey('reminder-daily-switch'));
      await tester.tap(byKey('reminder-time'));
      await tester.pumpAndSettle();
      expect(find.byType(TimePickerDialog), findsOneWidget);
      expect(
          find.descendant(
              of: find.byType(TimePickerDialog),
              matching: find.text('Reminder time')),
          findsOneWidget);
    });

    testWidgets('a scheduling failure keeps it off and says so',
        (tester) async {
      notifier.failSchedule = true;
      await pumpSettings(tester, reminders());
      await tapAndSettle(tester, byKey('reminder-daily-switch'));
      expect(switchValue(tester, 'reminder-daily-switch'), isFalse);
      expect(find.text('The reminder could not be set.'), findsOneWidget);
      expect(tester.widget<Text>(byKey('reminder-note')).style?.color,
          Theme.of(tester.element(byKey('reminder-note'))).colorScheme.error);
      expect(byKey('reminder-open-settings'), findsNothing);
      expect(stored().dailyReminderEnabled, isFalse);

      notifier.failSchedule = false;
      await tapAndSettle(tester, byKey('reminder-daily-switch'));
      expect(switchValue(tester, 'reminder-daily-switch'), isTrue);
      expect(byKey('reminder-note'), findsNothing);
      expect(stored().dailyReminderEnabled, isTrue);
    });

    testWidgets('hints switch persists', (tester) async {
      await pumpSettings(tester, reminders());
      await tapAndSettle(tester, byKey('reminder-hints-switch'));
      expect(switchValue(tester, 'reminder-hints-switch'), isFalse);
      expect(stored().hintsReadyNotificationEnabled, isFalse);
    });

    testWidgets('reminderTurnOn off removes the reminder rows only',
        (tester) async {
      await pumpSettings(tester, reminders(turnOn: false));
      expect(byKey('reminder-daily-switch'), findsNothing);
      expect(find.byKey(const Key('reminder-time')), findsNothing);
      expect(byKey('reminder-hints-switch'), findsOneWidget);
    });

    testWidgets('both flags off removes the section', (tester) async {
      await pumpSettings(tester, reminders(turnOn: false, hintsReady: false));
      expect(find.text('Reminders'), findsNothing);
      expect(byKey('reminder-hints-switch'), findsNothing);
    });
  });

  testWidgets('a hints tap selects the Insights tab', (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: HomeScreen(reminders: reminders(), settingsService: settings),
    ));
    await settle(tester);
    await tester.tap(find.text('NUIs'));
    await tester.pump(const Duration(milliseconds: 500));
    final tabs = DefaultTabController.of(tester.element(find.byType(TabBar)));
    expect(tabs.index, 1);

    notifier.onTap!(hintsPayload);
    await tester.pump(const Duration(milliseconds: 500));
    expect(tabs.index, 3, reason: 'Insights is the last of four tabs');
  });

  // The app start turns on a reminder that
  // waited for the permission once notifications are allowed.
  testWidgets('the app start turns on a reminder waiting for the permission',
      (tester) async {
    File('${tmp.path}/settings.json').writeAsStringSync(jsonEncode(
        const AppSettings(reminderAwaitingPermission: true).toJson()));
    notifier.isEnabled = true;
    await tester.runAsync(() async {
      await tester.pumpWidget(MaterialApp(
        home: HomeScreen(reminders: reminders(), settingsService: settings),
      ));
      await Future<void>.delayed(const Duration(milliseconds: 300));
    });
    for (var i = 0; i < 5 && !stored().dailyReminderEnabled; i++) {
      await settle(tester);
    }
    await settle(tester);
    expect(stored().dailyReminderEnabled, isTrue);
    expect(stored().reminderAwaitingPermission, isFalse);
    expect(notifier.calls, contains('schedule 9:0'));
    expect(find.text('Reminder on: every day at 09:00.'), findsOneWidget);
  });
}
