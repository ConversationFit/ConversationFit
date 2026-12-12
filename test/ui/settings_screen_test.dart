import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:whisper_ggml/whisper_ggml.dart' show WhisperModel;

import 'package:conversationfit/features/nuis/nui_reader.dart';
import 'package:conversationfit/features/nuis/session_recorder.dart';
import 'package:conversationfit/features/settings/app_settings.dart';
import 'package:conversationfit/features/settings/settings_service.dart';
import 'package:conversationfit/features/stt/stt_config.dart';
import 'package:conversationfit/ui/settings_screen.dart';

/// Widget tests run in a FakeAsync zone; `SettingsService`'s real
/// `dart:io` file reads complete on the real event loop, so give them real
/// time via runAsync, then pump bounded frames — same convention as
/// test/ui/ui_test.dart's local settle() (pumpAndSettle never settles
/// while a spinner animation is live).
Future<void> settle(WidgetTester tester) async {
  await tester
      .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 120)));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

/// For taps that trigger `SettingsService.update()`: that call chains
/// several sequential real `dart:io` awaits (exists → read → create dir →
/// write temp → rename), and tapping outside `runAsync` then merely hoping
/// a later `runAsync(delay)` drains them is flaky — each hop only gets a
/// real event-loop turn while the zone is genuinely real. Running the tap
/// itself inside `runAsync` lets the whole chain cascade in one go.
Future<void> tapAndSettle(WidgetTester tester, Finder finder) async {
  await tester.runAsync(() async {
    await tester.tap(finder);
    await Future<void>.delayed(const Duration(milliseconds: 200));
  });
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

/// Types [text] into the field and submits it from the keyboard, the way
/// a field commits without a save icon. The submit runs
/// inside `runAsync` for the same reason [tapAndSettle]'s tap does.
Future<void> submitAndSettle(
    WidgetTester tester, String key, String text) async {
  await tester.enterText(find.byKey(Key(key)), text);
  await tester.runAsync(() async {
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await Future<void>.delayed(const Duration(milliseconds: 200));
  });
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

void main() {
  late Directory tmp;
  late SettingsService service;
  late SessionRecorder sessionRecorder;

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('settings_screen_test');
    service = SettingsService(supportDirResolver: () async => tmp);
    sessionRecorder = SessionRecorder(supportDirResolver: () async => tmp);
    // Saving on, the state these tests exercise; the off default is pinned
    // in settings_service_test.dart.
    await service.update((c) => c.copyWith(nuiPersistenceEnabled: true));
  });

  tearDown(() {
    tmp.deleteSync(recursive: true);
  });

  Future<void> pumpScreen(WidgetTester tester,
      {Future<void> Function()? onDeleteAllData,
      ValueNotifier<bool>? recording,
      Future<String?> Function()? appVersion}) async {
    // Tall surface: the settings list (the numeric fields, the dropdowns,
    // the privacy copy and the Testing section) is longer than the default
    // 800x600 test viewport, which would otherwise leave the tail end of the
    // list unbuilt/offstage and unfindable.
    tester.view.physicalSize = const Size(800, 4200);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    // Pumped on the real event loop: reading a stored file takes more real
    // I/O hops than the fake-async zone lets through in one settle.
    await tester.runAsync(() async {
      await tester.pumpWidget(MaterialApp(
          home: SettingsScreen(
              service: service,
              sessionRecorder: sessionRecorder,
              onDeleteAllData: onDeleteAllData,
              recording: recording,
              appVersion: appVersion ?? () async => '0.2.9')));
      await Future<void>.delayed(const Duration(milliseconds: 300));
    });
    await settle(tester);
  }

  TextField field(WidgetTester tester, String key) =>
      tester.widget<TextField>(find.byKey(Key(key)));

  testWidgets('every setting renders with its current value',
      (tester) async {
    await pumpScreen(tester);

    expect(field(tester, 'settings-rolling-window').controller!.text, '180');
    expect(field(tester, 'settings-chunk-window').controller!.text, '30');
    // The range in the label, no helper line, no suffix.
    final labels = {
      'settings-rolling-window': 'Audio kept in memory (60–600 s)',
      'settings-chunk-window': 'Cycle length (30–60 s)',
      'settings-cycle-interval': 'Time between cycles (30–600 s)',
      'settings-retrospect-window': 'Audio saved before an NUI',
      'settings-test-session-max': 'Test sessions kept (1–1000)',
    };
    for (final MapEntry(:key, :value) in labels.entries) {
      final decoration = field(tester, key).decoration!;
      expect(decoration.labelText, value, reason: key);
      expect(decoration.helperText,
          key == 'settings-retrospect-window'
              ? '30 s up to audio kept in memory'
              : isNull,
          reason: key);
      expect(decoration.suffixText, isNull, reason: key);
    }
    expect(field(tester, 'settings-cycle-interval').controller!.text, '30');
    expect(field(tester, 'settings-retrospect-window').controller!.text, '120');
    // The setting nothing read is gone.
    expect(find.text('Sound measured every (1–30 s)'), findsNothing);
    expect(
        tester
            .widget<DropdownButton<int>>(
                find.byKey(const Key('settings-max-nuis')))
            .value,
        50);
    expect(find.text('Keep at most this many NUI recordings'), findsOneWidget);
    expect(
        find.text('Oldest removed first.'),
        findsOneWidget);
    expect(find.byKey(const Key('settings-stt-model')), findsOneWidget);
    // By model name, no help line.
    expect(find.text('Live speech model'), findsOneWidget);
    expect(find.text('Live transcript quality'), findsNothing);
    expect(find.textContaining('Runs every'), findsNothing);
    expect(find.byKey(const Key('settings-review-stt-model')), findsOneWidget);
    // Says what takes longer, and that detection is not affected.
    expect(
        find.text('Text of saved NUIs.'),
        findsOneWidget);
    expect(find.text('Transcript quality'), findsOneWidget);
    // Help lines in the body size, muted.
    final help = tester.widget<Text>(find.text('Oldest removed first.'));
    final theme = Theme.of(tester.element(find.byType(SettingsScreen)));
    expect(help.style?.fontSize, theme.textTheme.bodyMedium?.fontSize);
    expect(help.style?.color, theme.colorScheme.onSurfaceVariant);
    expect(find.byKey(const Key('settings-stt-variant')), findsOneWidget);
    expect(find.text('Model compression (live and review; not Turbo)'),
        findsOneWidget);
    // The size in the menu, no help line.
    expect(find.textContaining('is in between'), findsNothing);
    expect(
        find.descendant(
            of: find.byKey(const Key('settings-stt-variant')),
            matching: find.text('q5_1 (smallest)')),
        findsOneWidget);
    // Tiny, base and small.
    expect(
        tester
            .widget<DropdownButton<WhisperModel>>(
                find.byKey(const Key('settings-stt-model')))
            .items!
            .map((i) => i.value),
        [WhisperModel.tiny, WhisperModel.base, WhisperModel.small]);
    expect(
        find.descendant(
            of: find.byKey(const Key('settings-stt-model')),
            matching: find.text('base')),
        findsOneWidget);
    // Largest first.
    expect(
        tester
            .widget<DropdownButton<SttQuantization>>(
                find.byKey(const Key('settings-stt-variant')))
            .items!
            .map((i) => i.value),
        [SttQuantization.fp16, SttQuantization.q8_0, SttQuantization.q5_1]);
    expect(
        tester.widget<Text>(
            find.byKey(const Key('test-session-recording-copy'))).data,
        'Audio and transcript of every cycle. Uses a lot of storage.');
    // The text model as plain muted text, not a row.
    final slm =
        tester.widget<Text>(find.byKey(const Key('settings-slm-model')));
    expect(slm.data, 'Text model: Gemma 4 E2B (on this phone)');
    expect(slm.style?.color, theme.colorScheme.onSurfaceVariant);
    expect(
        find.ancestor(
            of: find.byKey(const Key('settings-slm-model')),
            matching: find.byType(ListTile)),
        findsNothing);
    // Advanced fields under their subheaders, in order.
    double top(Finder f) => tester.getTopLeft(f).dy;
    final timing = top(find.text('Cycle timing'));
    final models = top(find.text('Models'));
    expect(timing, lessThan(top(find.byKey(const Key('settings-chunk-window')))));
    expect(models, greaterThan(timing));
    expect(models, lessThan(top(find.byKey(const Key('settings-stt-model')))));
    // Both STT model dropdowns show their current (default) values: the live
    // path defaults to base, the review path to small.
    expect(
        (tester.widget(find.byKey(const Key('settings-stt-model')))
                as DropdownButton<WhisperModel>)
            .value,
        WhisperModel.base);
    expect(
        (tester.widget(find.byKey(const Key('settings-review-stt-model')))
                as DropdownButton<WhisperModel>)
            .value,
        WhisperModel.small);
    expect(find.byKey(const Key('settings-persistence-toggle')),
        findsOneWidget);
    expect(find.text('Save NUI recordings'), findsOneWidget);
  });

  // Saved NUIs, Data, Advanced with every
  // engineering field, About with the version only; no switch, nothing
  // collapsed.
  testWidgets('sections in order, every field shown', (tester) async {
    await pumpScreen(tester, onDeleteAllData: () async {});

    expect(find.text('Privacy'), findsNothing);
    expect(find.byType(ExpansionTile), findsNothing);
    expect(find.text('Developer options'), findsNothing);
    double top(Finder f) => tester.getTopLeft(f).dy;
    final nuis = top(find.text('Saved NUIs'));
    final save = top(find.byKey(const Key('settings-persistence-toggle')));
    final cap = top(find.byKey(const Key('settings-max-nuis')));
    final quality = top(find.byKey(const Key('settings-review-stt-model')));
    final data = top(find.text('Data'));
    final delete = top(find.byKey(const Key('delete-all-data')));
    final advanced = top(find.text('Advanced'));
    final rolling = top(find.byKey(const Key('settings-rolling-window')));
    final testing =
        top(find.byKey(const Key('test-session-recording-switch')));
    final about = top(find.text('About'));
    final version = top(find.byKey(const Key('settings-version')));
    expect(nuis, lessThan(save));
    expect(save, lessThan(cap));
    expect(cap, lessThan(quality));
    expect(quality, lessThan(data));
    expect(data, lessThan(delete));
    expect(delete, lessThan(advanced));
    expect(advanced, lessThan(rolling));
    expect(rolling, lessThan(testing));
    expect(testing, lessThan(about));
    expect(about, lessThan(version));
    expect(
        tester.widget<Text>(find.byKey(const Key('settings-version'))).data,
        'Version 0.2.9');
    expect(find.byKey(const Key('settings-about-text')), findsNothing);
    for (final key in [
      'settings-rolling-window',
      'settings-chunk-window',
      'settings-cycle-interval',
      'settings-retrospect-window',
      'settings-stt-model',
      'settings-stt-variant',
      'settings-slm-model',
      'settings-test-session-max',
      'test-sessions-stored',
    ]) {
      expect(find.byKey(Key(key)), findsOneWidget, reason: key);
    }
    expect(find.byKey(const Key('settings-cycle-log')), findsNothing);
    final list = tester.widget<ListView>(find.byKey(const Key('settings-list')));
    expect((list.padding! as EdgeInsets).bottom, greaterThanOrEqualTo(24));
  });

  // Medium is not offered on the device.
  testWidgets('the review model dropdown offers tiny, base, small and Turbo, not medium',
      (tester) async {
    await pumpScreen(tester);

    final review = tester.widget<DropdownButton<WhisperModel>>(
        find.byKey(const Key('settings-review-stt-model')));
    expect(
        review.items!.map((item) => item.value).toList(),
        const [
          WhisperModel.tiny,
          WhisperModel.base,
          WhisperModel.small,
          WhisperModel.turbo,
        ]);
    expect(review.items!.map((item) => item.value),
        isNot(contains(WhisperModel.medium)));
    // Plain model names, no speed or time claim.
    expect(
        review.items!.map((item) => (item.child as Text).data).toList(),
        const [
          'Tiny',
          'Base',
          'Small',
          'Turbo',
        ]);
  });

  testWidgets('editing rolling window to 300 persists across reload',
      (tester) async {
    await pumpScreen(tester);

    await submitAndSettle(tester, 'settings-rolling-window', '300');

    expect(find.text('Audio kept in memory (60–600 s)'), findsOneWidget);
    expect(
        (tester.widget(find.byKey(const Key('settings-rolling-window')))
                as TextField)
            .controller!
            .text,
        '300');

    final reloaded = SettingsService(supportDirResolver: () async => tmp);
    final stored = await tester.runAsync(reloaded.load);
    expect(stored!.rollingWindowSeconds, 300);
  });

  testWidgets(
      'out-of-bounds value shows explanation and leaves stored value unchanged',
      (tester) async {
    await pumpScreen(tester);

    await submitAndSettle(tester, 'settings-rolling-window', '30');

    expect(find.textContaining('Rolling window must be between 60 and 600'),
        findsOneWidget);
    expect(
        (tester.widget(find.byKey(const Key('settings-rolling-window')))
                as TextField)
            .controller!
            .text,
        '180'); // reverted to stored default

    final stored = await tester.runAsync(service.load);
    expect(stored!.rollingWindowSeconds, 180);
  });

  testWidgets('editing cycle interval to 120 persists across reload',
      (tester) async {
    await pumpScreen(tester);

    await submitAndSettle(tester, 'settings-cycle-interval', '120');

    expect(find.text('Time between cycles (30–600 s)'), findsOneWidget);
    expect(
        (tester.widget(find.byKey(const Key('settings-cycle-interval')))
                as TextField)
            .controller!
            .text,
        '120');

    final reloaded = SettingsService(supportDirResolver: () async => tmp);
    final stored = await tester.runAsync(reloaded.load);
    expect(stored!.cycleIntervalSeconds, 120);
  });

  testWidgets(
      'cycle interval out-of-bounds value shows explanation and leaves '
      'stored value unchanged', (tester) async {
    await pumpScreen(tester);

    await submitAndSettle(tester, 'settings-cycle-interval', '601');

    expect(
        find.textContaining('Cycle interval must be between 30 and 600'),
        findsOneWidget);
    expect(
        (tester.widget(find.byKey(const Key('settings-cycle-interval')))
                as TextField)
            .controller!
            .text,
        '30'); // reverted to stored default

    final stored = await tester.runAsync(service.load);
    expect(stored!.cycleIntervalSeconds, 30);
  });

  testWidgets('choosing 200 NUIs persists across reload', (tester) async {
    await pumpScreen(tester);

    expect(find.text('Keep at most this many NUI recordings'), findsOneWidget);
    final dropdown = tester.widget<DropdownButton<int>>(
        find.byKey(const Key('settings-max-nuis')));
    expect(dropdown.items!.map((i) => i.value).toList(),
        [25, 50, 100, 200, 500]);
    await tester.runAsync(() async {
      dropdown.onChanged!(200);
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    await settle(tester);

    expect(
        tester
            .widget<DropdownButton<int>>(
                find.byKey(const Key('settings-max-nuis')))
            .value,
        200);
    final reloaded = SettingsService(supportDirResolver: () async => tmp);
    final stored = await tester.runAsync(reloaded.load);
    expect(stored!.nuiRetentionMaxBundles, 200);
  });

  testWidgets('a stored NUI cap outside the list stays selectable',
      (tester) async {
    await tester.runAsync(() =>
        service.update((c) => c.copyWith(nuiRetentionMaxBundles: 75)));
    await pumpScreen(tester);

    final dropdown = tester.widget<DropdownButton<int>>(
        find.byKey(const Key('settings-max-nuis')));
    expect(dropdown.value, 75);
    expect(dropdown.items!.map((i) => i.value).toList(),
        [25, 50, 75, 100, 200, 500]);
    final stored = await tester.runAsync(service.load);
    expect(stored!.nuiRetentionMaxBundles, 75);
  });

  testWidgets(
      'the low-battery stop row is gone', (tester) async {
    await pumpScreen(tester);

    expect(find.byKey(const Key('settings-low-battery-stop')), findsNothing);
    expect(
        find.byKey(const Key('settings-low-battery-stop-copy')), findsNothing);
    expect(find.text('Stop capture below battery %'), findsNothing,
        reason: 'the battery is not a setting any more');
  });

  testWidgets('persistence toggle shows the privacy copy', (tester) async {
    await pumpScreen(tester);

    expect(find.byKey(const Key('settings-persistence-copy')), findsOneWidget);
    final copy =
        tester.widget<Text>(find.byKey(const Key('settings-persistence-copy')));
    expect(
        copy.data,
        'Audio and transcript of each NUI, on this phone.');
  });

  testWidgets('delete all data reads in the error colour', (tester) async {
    var wiped = 0;
    await pumpScreen(tester, onDeleteAllData: () async => wiped++);

    final error = Theme.of(tester.element(find.byKey(const Key('delete-all-data'))))
        .colorScheme
        .error;
    // No leading icon, aligned with the other rows.
    expect(
        tester
            .widget<ListTile>(find.byKey(const Key('delete-all-data')))
            .leading,
        isNull);
    expect(tester.widget<Text>(find.text('Delete all data')).style!.color,
        error);
    expect(
        find.text('NUIs, recordings and measurements.'),
        findsOneWidget);

    await tester.tap(find.byKey(const Key('delete-all-data')));
    await tester.pumpAndSettle();
    final confirm =
        tester.widget<FilledButton>(find.byKey(const Key('wipe-confirm')));
    expect(confirm.style!.backgroundColor!.resolve({}), error);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(wiped, 0);
  });

  testWidgets('test-session recording is off by default and says what it does',
      (tester) async {
    await pumpScreen(tester);

    final toggle = tester.widget(
            find.byKey(const Key('test-session-recording-switch')))
        as SwitchListTile;
    expect(toggle.value, kDebugMode,
        reason: 'on in debug builds, off in release');
    expect(find.text('Record test sessions'), findsOneWidget);
    expect(
        find.text('Audio and transcript of every cycle. Uses a lot of '
            'storage.'),
        findsOneWidget);
    expect(field(tester, 'settings-test-session-max').decoration!.labelText,
        'Test sessions kept (1–1000)');
  });

  testWidgets('turning test-session recording on persists it', (tester) async {
    await tester.runAsync(() => service.update(
        (c) => c.copyWith(testSessionRecordingEnabled: false)));
    await pumpScreen(tester);

    await tapAndSettle(
        tester, find.byKey(const Key('test-session-recording-switch')));

    final stored = await tester.runAsync(service.load);
    expect(stored!.testSessionRecordingEnabled, isTrue);
  });

  testWidgets('test-sessions kept out-of-bounds shows the 1 to 1000 bounds',
      (tester) async {
    // The field takes input only while every cycle is recorded.
    await tester.runAsync(() => service
        .update((c) => c.copyWith(testSessionRecordingEnabled: true)));
    await pumpScreen(tester);

    await submitAndSettle(tester, 'settings-test-session-max', '1001');

    expect(find.textContaining('between 1 and 1000'), findsOneWidget);
    final stored = await tester.runAsync(service.load);
    expect(stored!.testSessionMaxSessions, 1000);
  });

  // Nothing stored, the row says 0 and has no
  // delete.
  testWidgets('no stored sessions show a zero row and no delete',
      (tester) async {
    await pumpScreen(tester);

    expect(find.text('0 test sessions, 0 MB'), findsOneWidget);
    expect(find.byKey(const Key('delete-sessions')), findsNothing);
  });

  test('the sessions row counts sessions and megabytes', () {
    expect(sessionsLine(const SessionsSummary(sessionCount: 1, bytes: 0)),
        '1 test session, 0 MB');
    expect(
        sessionsLine(
            const SessionsSummary(sessionCount: 3, bytes: 12 * 1024 * 1024)),
        startsWith('3 test sessions, '));
  });

  testWidgets('delete asks for confirmation and cancelling keeps the sessions',
      (tester) async {
    await tester.runAsync(() async {
      await sessionRecorder.beginSession(DateTime.utc(2026, 1, 15, 19));
      await sessionRecorder.drain();
    });
    await pumpScreen(tester);
    // The summary walks the tree on real I/O, one settle behind the settings
    // load that precedes it.
    await settle(tester);
    expect(find.text('1 test session, 0 MB'), findsOneWidget);
    expect(
        (tester.widget<TextButton>(find.byKey(const Key('delete-sessions')))
                .child as Text)
            .data,
        'Delete');

    await tapAndSettle(tester, find.byKey(const Key('delete-sessions')));
    expect(find.byKey(const Key('delete-sessions-dialog')), findsOneWidget);

    await tapAndSettle(
        tester, find.byKey(const Key('delete-sessions-cancel')));
    expect(
        (await tester.runAsync(sessionRecorder.summary))!.sessionCount, 1);
  });

  testWidgets('confirming delete empties the tree and updates the line',
      (tester) async {
    await tester.runAsync(() async {
      await sessionRecorder.beginSession(DateTime.utc(2026, 1, 15, 19));
      await sessionRecorder.drain();
    });
    await pumpScreen(tester);
    await settle(tester);

    await tapAndSettle(tester, find.byKey(const Key('delete-sessions')));
    // Red like the other delete confirmations.
    expect(
        tester
            .widget<FilledButton>(
                find.byKey(const Key('delete-sessions-confirm')))
            .style!
            .backgroundColor!
            .resolve({}),
        Theme.of(tester.element(find.byKey(const Key('delete-sessions-dialog'))))
            .colorScheme
            .error);
    await tapAndSettle(
        tester, find.byKey(const Key('delete-sessions-confirm')));
    await settle(tester);

    expect(
        (await tester.runAsync(sessionRecorder.summary))!.sessionCount, 0);
    expect(find.text('0 test sessions, 0 MB'), findsOneWidget);
    expect(find.byKey(const Key('delete-sessions')), findsNothing);
  });

  // The first load is said, not a bare spinner.
  testWidgets('settings say Loading until the first load', (tester) async {
    await tester.pumpWidget(MaterialApp(
        home: SettingsScreen(
            service: service, sessionRecorder: sessionRecorder)));
    expect(find.byKey(const Key('loading-view')), findsOneWidget);
    expect(find.text('Loading…'), findsOneWidget);
  });

  // The cap waits for saving, the session cap for the
  // switch, a stored Accurate stays listed for live.
  testWidgets('caps wait for their switch; a stored live model stays',
      (tester) async {
    await tester.runAsync(() => service.update((c) => c.copyWith(
        nuiPersistenceEnabled: false,
        sttModel: WhisperModel.small,
        testSessionRecordingEnabled: false)));
    await pumpScreen(tester);

    expect(
        tester
            .widget<DropdownButton<int>>(
                find.byKey(const Key('settings-max-nuis')))
            .onChanged,
        isNull);
    // Transcript quality only applies to saved NUIs.
    expect(
        tester
            .widget<DropdownButton<WhisperModel>>(
                find.byKey(const Key('settings-review-stt-model')))
            .onChanged,
        isNull);
    expect(field(tester, 'settings-test-session-max').enabled, isFalse);
    expect(
        tester
            .widget<DropdownButton<WhisperModel>>(
                find.byKey(const Key('settings-stt-model')))
            .items!
            .map((i) => i.value),
        [WhisperModel.tiny, WhisperModel.base, WhisperModel.small]);

    await tapAndSettle(
        tester, find.byKey(const Key('test-session-recording-switch')));
    expect(field(tester, 'settings-test-session-max').enabled, isTrue);
    await tapAndSettle(
        tester, find.byKey(const Key('settings-persistence-toggle')));
    expect(
        tester
            .widget<DropdownButton<int>>(
                find.byKey(const Key('settings-max-nuis')))
            .onChanged,
        isNotNull);
  });

  // The wipe is busy while it runs and says how it
  // went; the row keeps its text and a SnackBar says
  // the result.
  testWidgets('delete all data says it is done', (tester) async {
    final wipe = Completer<void>();
    await pumpScreen(tester, onDeleteAllData: () => wipe.future);

    await tester.tap(find.byKey(const Key('delete-all-data')));
    await tester.pumpAndSettle();
    expect(
        find.text('Every NUI, recording and measurement on this phone is '
            'deleted. Your settings are kept. This cannot be undone.'),
        findsOneWidget);
    await tester.tap(find.byKey(const Key('wipe-confirm')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byKey(const Key('delete-all-progress')), findsOneWidget);
    expect(find.text('Delete all data'), findsOneWidget);
    expect(find.text('Deleting…'), findsNothing);
    final busy =
        tester.widget<ListTile>(find.byKey(const Key('delete-all-data')));
    expect(busy.onTap, isNull);
    expect(busy.enabled, isFalse);

    wipe.complete();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(
        tester.widget<Text>(find.byKey(const Key('delete-all-subtitle'))).data,
        'NUIs, recordings and measurements.');
    expect(find.text('Delete all data'), findsOneWidget);
    expect(
        find.descendant(
            of: find.byType(SnackBar),
            matching: find.text('All NUIs, recordings and measurements were '
                'deleted. Your settings are kept.')),
        findsOneWidget);
    expect(find.byKey(const Key('delete-all-progress')), findsNothing);
  });

  testWidgets('a failed delete all data says so', (tester) async {
    await pumpScreen(tester,
        onDeleteAllData: () async => throw StateError('disk'));

    await tester.tap(find.byKey(const Key('delete-all-data')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('wipe-confirm')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(
        find.descendant(
            of: find.byType(SnackBar),
            matching: find.text('All data could not be deleted. Try again.')),
        findsOneWidget);
    expect(
        tester.widget<Text>(find.byKey(const Key('delete-all-subtitle'))).data,
        'NUIs, recordings and measurements.');
    expect(find.textContaining('disk'), findsNothing);
  });

  testWidgets('a field also saves when it loses focus', (tester) async {
    await pumpScreen(tester);

    await tester.enterText(
        find.byKey(const Key('settings-chunk-window')), '45');
    await tester.runAsync(() async {
      FocusManager.instance.primaryFocus?.unfocus();
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    await tester.pump();

    final stored = await tester.runAsync(service.load);
    expect(stored!.chunkWindowSeconds, 45);
  });

  // A version that cannot be read shows "-".
  testWidgets('About shows a dash when the platform has no version',
      (tester) async {
    await pumpScreen(tester, appVersion: () async => null);
    expect(
        tester.widget<Text>(find.byKey(const Key('settings-version'))).data,
        'Version -');
  });

  // The study-team copy sits in Data,
  // before Delete all data, and opens its dialog.
  testWidgets('Data offers Copy for the study team', (tester) async {
    tester.view.physicalSize = const Size(800, 4200);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.runAsync(() async {
      await tester.pumpWidget(MaterialApp(
          home: SettingsScreen(
              service: service,
              sessionRecorder: sessionRecorder,
              onDeleteAllData: () async {},
              nuiReader: NuiReader(supportDirResolver: () async => tmp),
              appVersion: () async => null)));
      await Future<void>.delayed(const Duration(milliseconds: 300));
    });
    await settle(tester);

    final row = find.byKey(const Key('snapshot-export-button'));
    expect(
        find.descendant(of: row, matching: find.text('Copy for the study team')),
        findsOneWidget);
    expect(
        find.text('Measurements only, no audio, no words.'),
        findsOneWidget);
    expect(tester.getTopLeft(find.text('Data')).dy,
        lessThan(tester.getTopLeft(row).dy));
    expect(tester.getTopLeft(row).dy,
        lessThan(tester.getTopLeft(find.byKey(const Key('delete-all-data'))).dy));
    await tester.runAsync(() async {
      await tester.tap(row);
      await Future<void>.delayed(const Duration(milliseconds: 200));
    });
    await settle(tester);
    expect(find.text('No saved NUIs yet.'), findsOneWidget);
  });
  // A running recording would write pre-wipe audio
  // after the wipe, so "Delete all data" waits for it to stop.
  testWidgets('delete all data is off while recording', (tester) async {
    final recording = ValueNotifier(true);
    addTearDown(recording.dispose);
    var deleted = false;
    await pumpScreen(tester,
        recording: recording, onDeleteAllData: () async => deleted = true);

    ListTile row() =>
        tester.widget<ListTile>(find.byKey(const Key('delete-all-data')));
    expect(row().enabled, isFalse);
    expect(row().onTap, isNull);
    expect(find.text('Stop recording first.'), findsOneWidget);
    await tester.tap(find.byKey(const Key('delete-all-data')));
    await settle(tester);
    expect(find.text('Delete all data?'), findsNothing);
    expect(deleted, isFalse);

    recording.value = false;
    await tester.pump();
    expect(row().enabled, isTrue);
    expect(find.text('NUIs, recordings and measurements.'), findsOneWidget);
  });

  // The running session keeps the save switch and
  // the cap it read at start.
  testWidgets('saving and the cap wait for the stop', (tester) async {
    final recording = ValueNotifier(true);
    addTearDown(recording.dispose);
    await pumpScreen(tester, recording: recording);

    SwitchListTile save() => tester.widget<SwitchListTile>(
        find.byKey(const Key('settings-persistence-toggle')));
    DropdownButton<T> drop<T>(String key) =>
        tester.widget<DropdownButton<T>>(find.byKey(Key(key)));
    expect(save().onChanged, isNull);
    expect(save().value, isTrue);
    // The save row, the cap row and the test-session row each say it.
    expect(find.textContaining('Stop recording to change this.'),
        findsNWidgets(3));
    expect(drop<int>('settings-max-nuis').onChanged, isNull);
    expect(drop<WhisperModel>('settings-review-stt-model').onChanged,
        isNotNull);

    recording.value = false;
    await tester.pump();
    expect(save().onChanged, isNotNull);
    expect(find.textContaining('Stop recording to change this.'),
        findsNothing);
    expect(drop<int>('settings-max-nuis').onChanged, isNotNull);
  });

  // The running session keeps the test-session
  // switch it read at start too.
  testWidgets('the test-session switch waits for the stop', (tester) async {
    final recording = ValueNotifier(true);
    addTearDown(recording.dispose);
    await pumpScreen(tester, recording: recording);

    SwitchListTile tile() => tester.widget<SwitchListTile>(
        find.byKey(const Key('test-session-recording-switch')));
    expect(tile().onChanged, isNull);
    expect(
        find.descendant(
            of: find.byKey(const Key('test-session-recording-switch')),
            matching: find.textContaining('Stop recording to change this.')),
        findsOneWidget);

    recording.value = false;
    await tester.pump();
    expect(tile().onChanged, isNotNull);
    expect(find.textContaining('Stop recording to change this.'),
        findsNothing);
  });

  testWidgets('a dropdown row reads as one node', (tester) async {
    final handle = tester.ensureSemantics();
    await pumpScreen(tester);
    expect(
        find.ancestor(
            of: find.byKey(const Key('settings-max-nuis')),
            matching: find.byType(MergeSemantics)),
        findsOneWidget);
    final node =
        tester.getSemantics(find.byKey(const Key('settings-max-nuis')));
    expect(node.label, contains('Keep at most this many NUI recordings'));
    expect(node.label, contains('50'));
    handle.dispose();
  });

  testWidgets('test sessions stay visible after turning off',
      (tester) async {
    await tester.runAsync(() => service
        .update((c) => c.copyWith(testSessionRecordingEnabled: true)));
    await pumpScreen(tester);

    expect(find.text('Testing'), findsOneWidget);
    final tile = find.byKey(const Key('test-session-recording-switch'));
    expect(tester.widget<SwitchListTile>(tile).value, isTrue);

    await tapAndSettle(tester, tile);
    expect(tester.widget<SwitchListTile>(tile).value, isFalse);
    final stored = await tester.runAsync(service.load);
    expect(stored!.testSessionRecordingEnabled, isFalse);
  });

  // A write that fails puts the stored value back
  // and says so.
  testWidgets('a failed save reverts the switch and the field',
      (tester) async {
    File('${tmp.path}/settings.json')
        .writeAsStringSync('{"incidentPersistenceEnabled": true}');
    service = _FailingWrites(supportDirResolver: () async => tmp);
    await pumpScreen(tester);

    SwitchListTile save() => tester.widget<SwitchListTile>(
        find.byKey(const Key('settings-persistence-toggle')));
    expect(save().value, isTrue);
    await tapAndSettle(
        tester, find.byKey(const Key('settings-persistence-toggle')));
    expect(save().value, isTrue);
    expect(find.text('Could not save the setting.'), findsOneWidget);

    await submitAndSettle(tester, 'settings-rolling-window', '300');
    expect(field(tester, 'settings-rolling-window').controller!.text, '180');
    expect(field(tester, 'settings-rolling-window').decoration!.errorText,
        isNull);
  });
}

/// Every write fails, as on a full disk; reads work.
class _FailingWrites extends SettingsService {
  _FailingWrites({super.supportDirResolver});

  @override
  Future<SettingsUpdateResult> update(
          AppSettings Function(AppSettings current) mutate) async =>
      throw const FileSystemException('No space left on device');
}
