import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:conversationfit/features/analysis/noise_level.dart';
import 'package:conversationfit/features/audio_capture/ring_buffer.dart';
import 'package:conversationfit/features/nuis/nui_reader.dart';
import 'package:conversationfit/features/nuis/nui_severity.dart';
import 'package:conversationfit/features/nuis/nui_writer.dart';
import 'package:conversationfit/features/nuis/session_recorder.dart';
import 'package:conversationfit/features/nuis/snippet_player.dart';
import 'package:conversationfit/features/nuis/transcript_log.dart';
import 'package:conversationfit/features/analysis/analysis_service.dart';
import 'package:conversationfit/features/learning/difficulty_model.dart';
import 'package:conversationfit/features/learning/difficulty_trainer.dart';
import 'package:conversationfit/features/learning/model_store.dart';
import 'package:conversationfit/features/learning/synthetic_priors.dart';
import 'package:conversationfit/features/settings/settings_service.dart';
import 'package:conversationfit/features/storage/analysis_store.dart';
import 'package:conversationfit/main.dart' show deleteAllData;
import 'package:conversationfit/ui/facts.dart';
import 'package:conversationfit/ui/format.dart';
import 'package:conversationfit/ui/history_screen.dart';
import 'package:conversationfit/ui/nuis_screen.dart';
import 'package:conversationfit/ui/overview_screen.dart';
import 'package:conversationfit/ui/recommendation.dart';
import 'package:conversationfit/ui/settings_screen.dart';

class _FfiBackend implements StoreBackend {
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
          version: version, onCreate: onCreate, onUpgrade: onUpgrade),
    );
  }
}

AnalysisEvent _event(int ts, {bool difficulty = true, double snr = 20}) =>
    AnalysisEvent(
      tsMillis: ts,
      difficulty: difficulty,
      freqSummaryDb: List<double>.filled(8, snr),
    );

DifficultyModel _trainedModel() {
  final model = DifficultyModel.seeded(7);
  for (var e = 0; e < 10; e++) {
    model.trainEpoch(SyntheticPriors(7).batch(500));
  }
  return model;
}

/// A gated-cycle event fixture: a cycle
/// no classifier judged, carrying the gate that stopped it.
AnalysisEvent _gatedEvent(int ts, GateReason reason, {double snr = 15}) =>
    AnalysisEvent(
      tsMillis: ts,
      difficulty: false,
      freqSummaryDb: List<double>.filled(8, snr),
      gateReason: reason,
    );

/// A user-labelled event fixture (the `_event` helper writes `detector`).
AnalysisEvent _userEvent(int ts, {double snr = 25}) =>
    AnalysisEvent(
      tsMillis: ts,
      difficulty: true,
      freqSummaryDb: List<double>.filled(8, snr),
      source: EventSource.user,
    );

/// Fixed millis for a fine-tuned checkpoint's `lastTrainedAtMillis` — a
/// instant away from the year boundary for the local-time formatter.
final int _fineTunedAtMillis =
    DateTime.utc(2100, 1, 10, 1, 30).millisecondsSinceEpoch;

/// Train-now spy that stamps a deterministic fine-tuned [TrainingStats] on
/// the model (no weight change needed — the card reads `model.stats`) and
/// returns a [TrainOutcome], mirroring [DifficultyTrainerHook].
Future<TrainOutcome?> _fakeTrainSetsStats({
  required AnalysisStore store,
  required DifficultyModel model,
  required DifficultyModelStore modelStore,
}) async {
  model.stats = TrainingStats(
    trainRuns: 1,
    lastTrainedAtMillis: _fineTunedAtMillis,
    trainedOnEvents: 6,
    userLabelledEvents: 2,
    lossBefore: 0.500,
    lossAfter: 0.300,
  );
  return TrainOutcome(model.stats);
}

/// Train-now spy that fails — the card must catch it and show inline error
/// text, never rethrow.
Future<TrainOutcome?> _fakeTrainThrows({
  required AnalysisStore store,
  required DifficultyModel model,
  required DifficultyModelStore modelStore,
}) async {
  throw StateError('trainer boom');
}

Future<void> settle(WidgetTester tester) async {
  // Widget tests run in a FakeAsync zone; sqflite-FFI I/O completes on the
  // REAL event loop, so give it real time via runAsync, then pump bounded
  // frames (pumpAndSettle never settles while a spinner animation is live).
  await tester.runAsync(() => Future<void>.delayed(
      const Duration(milliseconds: 120)));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

/// Repeats [settle] until [condition] holds (checked after each pump) or
/// [timeout] elapses. A wipe confirmation now chains store I/O *and*
/// [NuiWriter] dart:io calls (bundle delete) before its final
/// `setState`; a single [settle] round's fixed real-time window isn't
/// reliably enough for that whole chain to drain, so this gives it several
/// rounds instead of guessing one bigger delay.
Future<void> settleUntil(WidgetTester tester, bool Function() condition,
    {Duration timeout = const Duration(seconds: 3)}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition() && DateTime.now().isBefore(deadline)) {
    await settle(tester);
  }
}

/// For taps that themselves kick off real `dart:io` work before the next
/// frame (the snapshot-export button reads every bundle's `snapshot.json`
/// before opening its dialog) — same convention as
/// test/ui/settings_screen_test.dart's tapAndSettle.
Future<void> tapAndSettle(WidgetTester tester, Finder finder) async {
  await tester.runAsync(() async {
    await tester.tap(finder);
    await Future<void>.delayed(const Duration(milliseconds: 200));
  });
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

/// A page with one button opening "Copy for the study team" over [reader],
/// as Settings > Data does.
Future<void> pumpCopyHost(WidgetTester tester, NuiReader reader) async {
  await tester.pumpWidget(MaterialApp(
    home: Scaffold(
      body: Builder(
        builder: (context) => TextButton(
          key: const Key('open-copy'),
          onPressed: () => showStudyTeamCopy(context, reader),
          child: const Text('Open'),
        ),
      ),
    ),
  ));
  await settle(tester);
}

void main() {
  group('recommendation rules', () {
    test('hard loud tier + audiologist band note', () {
      final avg = List<double>.filled(8, 30.0)..[2] = 15.0; // band-2 deficit
      final s = AnalysisSummary(
        eventCount: 10,
        countPerLevel: const {NoiseLevel.loud: 10},
        propensityPerLevel: const {NoiseLevel.loud: 0.7},
        avgFreqSummaryDb: avg,
      );
      final recs = recommendationsFor(s);
      expect(recs.any((r) => r.title == 'Difficult: loud surroundings'),
          isTrue);
      expect(
          recs.any((r) =>
              r.title.contains('audiologist') &&
              r.body.contains('354–595 Hz')),
          isTrue,
          reason: 'band 2 (354-595 Hz) sits >=10 dB below the median');
    });

    test('summary groups by noise level, no level as moderate', () {
      AnalysisEvent at(int ts, double? rmsDbfs) => AnalysisEvent(
            tsMillis: ts,
            difficulty: true,
            rmsDbfs: rmsDbfs,
            freqSummaryDb: List<double>.filled(8, 20),
          );
      final s = AnalysisSummary.fromEvents(
          [at(1, -20), at(2, -25), at(3, -50), at(4, null), at(5, -40)],
          _trainedModel());
      expect(s.countPerLevel, {
        NoiseLevel.loud: 2,
        NoiseLevel.quiet: 1,
        NoiseLevel.moderate: 2,
      });
      expect(s.propensityPerLevel.keys, unorderedEquals(s.countPerLevel.keys));
    });

    test('mixed tier and empty-state fallback', () {
      final mixed = AnalysisSummary(
        eventCount: 4,
        countPerLevel: const {NoiseLevel.moderate: 4},
        propensityPerLevel: const {NoiseLevel.moderate: 0.4},
        avgFreqSummaryDb: List<double>.filled(8, 30.0),
      );
      expect(recommendationsFor(mixed).first.title, 'Mixed: moderate noise');

      final empty = AnalysisSummary(
        eventCount: 0,
        countPerLevel: const {},
        propensityPerLevel: const {},
        avgFreqSummaryDb: List<double>.filled(8, 0),
      );
      expect(recommendationsFor(empty).single.title, 'All clear');
    });
  });

  group('surfaces', () {
    late Directory tmp;
    late AnalysisStore store;

    setUp(() async {
      tmp = Directory.systemTemp.createTempSync('ui_test');
      store = AnalysisStore(
        backend: _FfiBackend(),
        keyProvider: () async => 'ui-key',
        path: '${tmp.path}/analysis.db',
      );
      await store.open();
    });

    tearDown(() async {
      await store.close();
      tmp.deleteSync(recursive: true);
    });

    testWidgets('cycle log lists events and the export JSON is complete',
        (tester) async {
      await tester.runAsync(() async {
        await store.addEvent(_event(1000));
        await store.addEvent(_event(2000, difficulty: false));
      });
      await tester.pumpWidget(MaterialApp(
          home: HistoryScreen(
              store: store,
              writer: NuiWriter(supportDirResolver: () async => tmp))));
      await settle(tester);

      expect(find.textContaining('Noise not measured'), findsNWidgets(2));

      // Copy log copies every event, with no dialog.
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String;
        }
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null));
      // An icon on the count row, nothing floats over the list.
      expect(find.byType(FloatingActionButton), findsNothing);
      expect(find.byKey(const Key('export-button')), findsOneWidget);
      expect(
          tester.widget<Text>(find.byKey(const Key('cycle-log-header'))).data,
          'Cycles (2)');
      expect(
          tester
              .widget<IconButton>(find.byKey(const Key('export-button')))
              .tooltip,
          'Copy cycle log');
      await tester.tap(find.byKey(const Key('export-button')));
      await settle(tester);
      final exported = jsonDecode(copied!) as Map<String, dynamic>;
      expect(exported['events'], hasLength(2));
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.text('Cycle log copied.'), findsOneWidget);
    });

    testWidgets(
        'wipe dialog states recordings are deleted; confirm wipes store, '
        'bundles and test sessions, cancel leaves all three',
        (tester) async {
      final writer = NuiWriter(supportDirResolver: () async => tmp);
      late Directory bundleDir;
      await tester.runAsync(() async {
        await store.addEvent(_event(1000));
        final result = await writer.capture(
          trigger: NuiTrigger.autodetected,
          span: SpanRead(
            samples: List<int>.generate(10, (i) => i),
            sampleRateHz: 16000,
            requestedOffset: Duration.zero,
            requestedLength: const Duration(seconds: 30),
            coveredOffset: Duration.zero,
            coveredLength: const Duration(seconds: 10),
            clamped: false,
          ),
          pointOfTime: DateTime.utc(2100, 1, 1, 15),
          transcriptLines: const [],
          difficulty: true,
          snrSeries: const [],
        );
        bundleDir = Directory(result.bundleDirPath);
      });

      // A model fine-tuned on those events, reset by the wipe.
      final modelStore =
          DifficultyModelStore('${tmp.path}/difficulty_model.json');
      final model = DifficultyModel.seeded(1)
        ..stats = const TrainingStats(trainRuns: 3, trainedOnEvents: 40);
      await tester.runAsync(() => modelStore.save(model));
      final analysis =
          AnalysisService(store: store, model: model, modelStore: modelStore);

      // A stored test session, which the wipe must remove as well.
      final sessionDir = Directory(
          '${tmp.path}/${SessionRecorder.sessionsDirName}/s1')
        ..createSync(recursive: true);

      // Settings > Privacy "Delete all data", wired through the shell's own
      // function: the store, the bundle tree and the test sessions.
      tester.view.physicalSize = const Size(800, 4200);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(MaterialApp(
          home: SettingsScreen(
        service: SettingsService(supportDirResolver: () async => tmp),
        sessionRecorder: SessionRecorder(supportDirResolver: () async => tmp),
        onDeleteAllData: () => deleteAllData(analysis, writer,
            SessionRecorder(supportDirResolver: () async => tmp)),
      )));
      await settle(tester);

      await tester.tap(find.byKey(const Key('delete-all-data')));
      await settle(tester);
      expect(
        find.textContaining('Every NUI, recording and measurement on this '
            'phone is deleted.'),
        findsOneWidget,
      );

      // Cancel leaves the store row and the bundle intact.
      await tester.tap(find.text('Cancel'));
      await settle(tester);
      expect(await tester.runAsync(store.count), 1);
      expect(bundleDir.existsSync(), isTrue);
      expect(sessionDir.existsSync(), isTrue);

      // Confirm wipes all three.
      await tester.tap(find.byKey(const Key('delete-all-data')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('wipe-confirm')));
      await settleUntil(tester, () => !sessionDir.existsSync());
      expect(await tester.runAsync(store.count), 0);
      expect(bundleDir.existsSync(), isFalse);
      expect(sessionDir.existsSync(), isFalse);
      await settleUntil(tester, () => !model.stats.hasTrained);
      expect(model.stats.trainRuns, 0);
      final checkpoint = DifficultyModel.fromCheckpointJson(
          File(modelStore.checkpointPath).readAsStringSync());
      expect(checkpoint.stats.trainRuns, 0);
      // The result stays on the row.
      await settleUntil(
          tester,
          () => find
              .text('All NUIs, recordings and measurements were deleted. '
                  'Your settings are kept.')
              .evaluate()
              .isNotEmpty);
    });

    testWidgets(
        'cycle log rows name the source and open only a live NUIRef',
        (tester) async {
      await tester.runAsync(() async {
        await store.addEvent(AnalysisEvent(
          tsMillis: 1000,
          difficulty: true,
          freqSummaryDb: List<double>.filled(8, 20),
          source: EventSource.user,
          nuiRef: null,
        ));
        await store.addEvent(AnalysisEvent(
          tsMillis: 2000,
          difficulty: false,
          freqSummaryDb: List<double>.filled(8, 20),
          source: EventSource.detector,
          nuiRef: '21000102T010000Z-autodetected',
        ));
        await store.addEvent(AnalysisEvent(
          tsMillis: 3000,
          difficulty: true,
          freqSummaryDb: List<double>.filled(8, 20),
          source: EventSource.detector,
          nuiRef: '21000102T020000Z-autodetected',
        ));
      });

      await tester.pumpWidget(MaterialApp(
          home: HistoryScreen(
              store: store,
              writer: NuiWriter(supportDirResolver: () async => tmp),
              reader: NuiReader(supportDirResolver: () async => tmp))));
      await settle(tester);

      expect(
          find.text('Flagged by you · Not saved · Noise not measured · '
              'Mic: not recorded'),
          findsOneWidget);
      expect(find.byIcon(Icons.flag_outlined), findsOneWidget);
      expect(find.text('No NUI · Noise not measured · Mic: not recorded'),
          findsOneWidget);
      // The NUIs list's words for a live automatic NUI.
      expect(
          find.text('Found by the app · Noise not measured · '
              'Mic: not recorded'),
          findsOneWidget);
      // Only the detector rows' refs are non-null, so only they open.
      expect(find.byIcon(Icons.chevron_right), findsNWidgets(2));
      expect(
          find.descendant(
              of: find.byType(ListView), matching: find.byType(IconButton)),
          findsNothing);
    });

    testWidgets(
        'history review affordance opens the NUI detail for that bundle',
        (tester) async {
      final writer = NuiWriter(supportDirResolver: () async => tmp);
      late String bundleName;
      await tester.runAsync(() async {
        final result = await writer.capture(
          trigger: NuiTrigger.autodetected,
          span: SpanRead(
            samples: List<int>.generate(10, (i) => i),
            sampleRateHz: 16000,
            requestedOffset: Duration.zero,
            requestedLength: const Duration(seconds: 30),
            coveredOffset: Duration.zero,
            coveredLength: const Duration(seconds: 10),
            clamped: false,
          ),
          pointOfTime: DateTime.utc(2100, 1, 1, 15),
          transcriptLines: const [],
          difficulty: true,
          snrSeries: const [
            [1, 2, 3, 4, 5, 6, 7, 8]
          ],
        );
        bundleName = result.bundleName;
        await store.addEvent(AnalysisEvent(
          tsMillis: 1000,
          difficulty: true,
          freqSummaryDb: List<double>.filled(8, 20),
          nuiRef: bundleName,
        ));
      });

      await tester.pumpWidget(MaterialApp(
          home: HistoryScreen(
        store: store,
        writer: writer,
        reader: NuiReader(supportDirResolver: () async => tmp),
        // No platform channel is registered for just_audio in the
        // widget-test harness — go through the stub.
        playerFactory: StubSnippetPlayer.new,
      )));
      await settle(tester);

      await tester.tap(find.byType(ListTile));
      await settleUntil(
          tester, () => find.byKey(const Key('nui-play')).evaluate().isNotEmpty);

      // Detail app bar title: the NUI's local time, not the bundle name.
      expect(find.text(
          formatRelativeStamp(NuiReader.timestampOf(bundleName))),
          findsOneWidget);
    });

    testWidgets(
        'snapshot export produces a bundle-keyed JSON array without '
        'transcript content; an empty tree offers no copy', (tester) async {
      final writer = NuiWriter(supportDirResolver: () async => tmp);
      final reader = NuiReader(supportDirResolver: () async => tmp);

      // The JSON preview always shows. The copy
      // is opened from Settings > Data.
      await pumpCopyHost(tester, reader);
      await tapAndSettle(tester, find.byKey(const Key('open-copy')));

      // Nothing to copy with an empty tree: the dialog says so, with Close
      // only.
      expect(find.text('No saved NUIs yet.'),
          findsOneWidget);
      expect(find.byKey(const Key('snapshot-export-copy')), findsNothing);
      await tapAndSettle(tester, find.text('Close'));
      expect(find.byType(AlertDialog), findsNothing);

      // Seed one NUI whose transcript carries a marker string that
      // must never leak into the snapshot export.
      late String bundleName;
      await tester.runAsync(() async {
        final result = await writer.capture(
          trigger: NuiTrigger.autodetected,
          span: SpanRead(
            samples: List<int>.generate(10, (i) => i),
            sampleRateHz: 16000,
            requestedOffset: Duration.zero,
            requestedLength: const Duration(seconds: 30),
            coveredOffset: Duration.zero,
            coveredLength: const Duration(seconds: 10),
            clamped: false,
          ),
          pointOfTime: DateTime.utc(2100, 1, 1, 15),
          transcriptLines: [
            // Audio window ending at pointOfTime: start, end, text.
            TranscriptLine(
                DateTime.utc(2100, 1, 1, 14, 59, 50),
                DateTime.utc(2100, 1, 1, 15),
                'do-not-leak-transcript'),
          ],
          difficulty: true,
          snrSeries: const [
            [1, 2, 3, 4, 5, 6, 7, 8]
          ],
        );
        bundleName = result.bundleName;
      });

      await tapAndSettle(tester, find.byKey(const Key('open-copy')));
      await settleUntil(tester,
          () => find.byType(SelectableText).evaluate().isNotEmpty);
      final selectable =
          tester.widget<SelectableText>(find.byType(SelectableText));
      final json = selectable.data!;
      final decoded = jsonDecode(json) as List<dynamic>;
      expect(decoded, hasLength(1));
      expect(decoded.single['bundle_name'], bundleName);
      expect(
        decoded.single['snapshot']['freq_summary_series_db'],
        [
          [1, 2, 3, 4, 5, 6, 7, 8]
        ],
      );
      expect(json, isNot(contains('do-not-leak-transcript')));
    });

    testWidgets(
        'export shows the count line and the JSON and copies the full JSON',
        (tester) async {
      final writer = NuiWriter(supportDirResolver: () async => tmp);
      final reader = NuiReader(supportDirResolver: () async => tmp);
      await tester.runAsync(() async {
        await writer.capture(
          trigger: NuiTrigger.autodetected,
          span: SpanRead(
            samples: List<int>.generate(10, (i) => i),
            sampleRateHz: 16000,
            requestedOffset: Duration.zero,
            requestedLength: const Duration(seconds: 30),
            coveredOffset: Duration.zero,
            coveredLength: const Duration(seconds: 10),
            clamped: false,
          ),
          pointOfTime: DateTime.utc(2100, 1, 1, 15),
          transcriptLines: const [],
          difficulty: true,
          snrSeries: const [
            [1, 2, 3, 4, 5, 6, 7, 8]
          ],
          decision: const NuiDecision(
              source: 'rule_fallback',
              latencyMs: 12,
              evidence: 'quoted-words-must-stay',
              reason: 'llm_busy'),
        );
      });
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String;
        }
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null));

      await pumpCopyHost(tester, reader);
      await tapAndSettle(tester, find.byKey(const Key('open-copy')));
      await settleUntil(tester,
          () => find.byKey(const Key('export-note')).evaluate().isNotEmpty);

      expect(
          find.text('1 saved NUI: date, time, noise, difficulty, '
              'measurements. No audio, no words.'),
          findsOneWidget);
      // The dialog title names the study team, Copy is filled.
      expect(find.text('Copy for the study team?'), findsOneWidget);
      expect(find.widgetWithText(FilledButton, 'Copy'), findsOneWidget);
      expect(find.byKey(const Key('export-json')), findsOneWidget);
      expect(find.text('Cancel'), findsOneWidget);

      await tapAndSettle(
          tester, find.byKey(const Key('snapshot-export-copy')));
      // The dialog itself says what to do next, since the clipboard
      // preview can cover a SnackBar.
      expect(
          find.text('Copied. Paste it into a message to the study team.'),
          findsOneWidget);
      await tapAndSettle(
          tester, find.byKey(const Key('snapshot-export-done')));
      expect(find.byType(AlertDialog), findsNothing);
      // A readable line first, then the complete JSON.
      final text = copied!;
      expect(
          text,
          startsWith('${formatDayStamp(DateTime.utc(2100, 1, 1, 15))}'
              ' · Found by the app'));
      const head = '\n\nMeasurements (JSON):\n';
      expect(text, contains(head));
      final decoded =
          jsonDecode(text.substring(text.indexOf(head) + head.length))
              as List<dynamic>;
      expect(decoded, hasLength(1));
      expect(decoded.single['snapshot']['freq_summary_series_db'], [
        [1, 2, 3, 4, 5, 6, 7, 8]
      ]);
      // No words leave with it: the decision keeps its code labels only.
      expect(text, isNot(contains('quoted-words-must-stay')));
      expect(decoded.single['snapshot']['decision'],
          {'source': 'rule_fallback', 'latency_ms': 12, 'reason': 'llm_busy'});
    });

    // The Learning card lives at the bottom of a long ListView; give it a
    // tall viewport so the card (and its Train-now button) is built and
    // findable — same convention as settings_screen_test.dart's pumpScreen.
    void tallViewport(WidgetTester tester) {
      tester.view.physicalSize = const Size(800, 2600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
    }

    String value(WidgetTester tester, String key) =>
        tester.widget<Text>(find.byKey(Key(key))).data!;

    testWidgets('overview renders recommendation card + EQ mockup',
        (tester) async {
      await tester.runAsync(() async {
        for (var i = 0; i < 6; i++) {
          await store.addEvent(
              _event(1000 + i, snr: 8.0));
        }
      });
      tallViewport(tester);
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: OverviewScreen(
        store: store,
        model: _trainedModel(),
        // The card is off by default (not agreed product copy);
        // this test covers the rule table's rendering, so turn it on here.
        overviewRecommendations: true,
        overviewFrequencyProfile: true,
      ))));
      await settle(tester);

      expect(value(tester, 'insights-nui-count'), startsWith('6 total'));
      expect(find.textContaining('moderate noise'), findsWidgets);
      expect(find.text('Frequency profile'), findsOneWidget);
      expect(find.textContaining('EQ curve (mockup)'), findsWidgets);
      expect(find.text('Hearing-aid adjustment simulation'), findsOneWidget);
    });

    // Label: value rows, no sentences; data that
    // does not exist yet reads "none yet".
    testWidgets('insights shows the facts with nothing stored',
        (tester) async {
      tallViewport(tester);
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: OverviewScreen(
        store: store,
        model: _trainedModel(),
        reader: _KeptReader(0),
      ))));
      await settle(tester);

      expect(value(tester, 'insights-recording'), 'Off');
      expect(value(tester, 'insights-last-recording'), 'none yet');
      expect(value(tester, 'insights-since'), 'none yet');
      expect(value(tester, 'insights-nui-count'), '0 total · 0 today');
      expect(value(tester, 'insights-saved'), '0');
      expect(value(tester, 'learning-events-count'), '0');
      expect(find.text('No NUIs yet. NUIs are counted while recording is on.'),
          findsNothing);
      expect(find.text('Frequency profile'), findsOneWidget);
      expect(find.byType(ExpansionTile), findsNothing);
    });

    testWidgets('insights counts NUIs by source, saved, severity and noise',
        (tester) async {
      var opened = 0;
      await tester.runAsync(() async {
        for (var i = 0; i < 4; i++) {
          await store.addEvent(AnalysisEvent(
              tsMillis: 1000 + i,
              difficulty: true,
              rmsDbfs: -20,
              freqSummaryDb: List<double>.filled(8, 20)));
        }
        await store.addEvent(AnalysisEvent(
            tsMillis: 2000,
            difficulty: true,
            rmsDbfs: -60,
            freqSummaryDb: List<double>.filled(8, 20)));
        await store.addEvent(_userEvent(2500));
        await store.addEvent(_event(3000, difficulty: false));
      });
      final recording = ValueNotifier(true);
      final last = ValueNotifier<LastRecording?>(
          (length: const Duration(seconds: 10), nuis: 0));
      addTearDown(recording.dispose);
      addTearDown(last.dispose);
      tallViewport(tester);
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: OverviewScreen(
        store: store,
        model: _trainedModel(),
        reader: _KeptReader(2, severity: NuiSeverity.high),
        recording: recording,
        lastRecording: last,
        onOpenNuis: () => opened++,
      ))));
      await settle(tester);

      expect(value(tester, 'insights-recording'), 'On');
      expect(value(tester, 'insights-last-recording'), '0:10, 0 NUIs');
      expect(value(tester, 'insights-nui-count'), startsWith('6 total'));
      expect(value(tester, 'insights-by-source'),
          '5 found by the app · 1 flagged by you');
      expect(value(tester, 'insights-saved'), '2');
      expect(value(tester, 'insights-severity'), '0 low · 0 medium · 2 high · 0 not rated');
      expect(value(tester, 'insights-nui-noise'),
          '1 quiet · 0 some noise · 4 loud · 1 not measured');
      expect(value(tester, 'learning-events-count'), '6');
      await tester.tap(find.byKey(const Key('insights-open-nuis')));
      expect(opened, 1);

      // The shell's values are followed live.
      recording.value = false;
      last.value = (length: const Duration(seconds: 75), nuis: 1);
      await tester.pump();
      expect(value(tester, 'insights-recording'), 'Off');
      expect(value(tester, 'insights-last-recording'), '1:15, 1 NUI');
    });

    // Loading is said, not a bare spinner.
    testWidgets('insights says Loading until the store is read',
        (tester) async {
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: OverviewScreen(
        store: store,
        model: _trainedModel(),
        reader: _KeptReader(0),
      ))));
      expect(find.text('Loading…'), findsOneWidget);
      await settle(tester);
      expect(find.text('Loading…'), findsNothing);
    });

    test('level counts name every level and the unmeasured ones', () {
      expect(levelCounts([-60, -40, -20, -20, null]),
          '1 quiet · 1 some noise · 2 loud · 1 not measured');
      expect(levelCounts(const []),
          '0 quiet · 0 some noise · 0 loud · 0 not measured');
    });


    testWidgets(
        'learning card shows counts, per-level propensities, and bootstrap-only '
        'copy', (tester) async {
      await tester.runAsync(() async {
        for (var i = 0; i < 4; i++) {
          await store.addEvent(_event(1000 + i, snr: 8.0));
        }
        for (var i = 0; i < 2; i++) {
          await store.addEvent(_userEvent(2000 + i));
        }
      });
      tallViewport(tester);
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: OverviewScreen(
                  store: store,
                  model: _trainedModel()))));
      await settle(tester);

      // 6 events total, 2 of them user-labelled.
      expect(value(tester, 'learning-events-count'), '4');
      expect(value(tester, 'insights-flagged'), '2');

      // A never-fine-tuned model reads as the starter model.
      expect(
          tester
              .widget<Text>(find.byKey(const Key('learning-model-state')))
              .data,
          'Starter, not trained yet');
      expect(find.text('Chance hard to follow'), findsOneWidget);

      // Every noise level gets a propensity line (quiet/loud via the
      // synthetic-nominal fallback since these events carry no level).
      final prop = find.byKey(const Key('learning-level-propensity'));
      expect(prop, findsOneWidget);
      // The app's noise words.
      expect(find.textContaining('Moderate'), findsNothing);
      for (final label in ['Quiet ', 'Some noise ', 'Loud noise ']) {
        expect(value(tester, 'learning-level-propensity'), contains(label));
      }

      // Privacy caption present; no Train-now action without a wired trainer.
      expect(
          tester.widget<Text>(find.byKey(const Key('learning-privacy'))).data,
          'on this phone only');
      expect(find.byKey(const Key('learning-train-now')), findsNothing);

      // No gated cycles in this store: the line reads zeros rather than
      // vanishing.
      expect(
          tester
              .widget<Text>(find.byKey(const Key('learning-gated-count')))
              .data,
          '0 no speech · 0 unclear');
    });

    // The Learning card is
    // where the app already turns stored events into counts, so the two
    // suppression paths become readable there, separately, since they
    // suppress different things.
    testWidgets('learning card counts each suppression path separately',
        (tester) async {
      await tester.runAsync(() async {
        for (var i = 0; i < 3; i++) {
          await store.addEvent(_event(1000 + i));
        }
        for (var i = 0; i < 5; i++) {
          await store.addEvent(_gatedEvent(2000 + i, GateReason.speechGated));
        }
        for (var i = 0; i < 2; i++) {
          await store.addEvent(
              _gatedEvent(3000 + i, GateReason.transcriptUnreliable));
        }
      });
      tallViewport(tester);
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: OverviewScreen(
                  store: store,
                  model: _trainedModel()))));
      await settle(tester);

      expect(
          tester
              .widget<Text>(find.byKey(const Key('learning-gated-count')))
              .data,
          '5 no speech · 2 unclear');
      // The events total still counts every stored cycle, gated included.
      expect(value(tester, 'learning-events-count'), '10');
    });

    testWidgets('learning card shows a fine-tuned model state', (tester) async {
      await tester.runAsync(() async {
        await store.addEvent(_event(1000));
      });
      final model = _trainedModel()
        ..stats = TrainingStats(
          trainRuns: 2,
          lastTrainedAtMillis: _fineTunedAtMillis,
          trainedOnEvents: 6,
          userLabelledEvents: 2,
          lossBefore: 0.512,
          lossAfter: 0.318,
        );
      tallViewport(tester);
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: OverviewScreen(
                  store: store, model: model))));
      await settle(tester);

      final state = tester
          .widget<Text>(find.byKey(const Key('learning-model-state')))
          .data!;
      // In words, the loss on its own line.
      expect(state, contains('Trained 2×'));
      expect(state, endsWith('on 6 cycles'));
      expect(
          tester.widget<Text>(find.byKey(const Key('learning-model-loss'))).data,
          '0.512 → 0.318');
      expect(
          state,
          contains('last ${formatRelativeStamp(
              DateTime.fromMillisecondsSinceEpoch(_fineTunedAtMillis))} ·'));
    });

    testWidgets('train now fine-tunes and refreshes the card', (tester) async {
      await tester.runAsync(() async {
        await store.addEvent(_event(1000));
      });
      tallViewport(tester);
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: OverviewScreen(
        store: store,
        model: _trainedModel(),
        trainer: _fakeTrainSetsStats,
        modelStore: DifficultyModelStore('${tmp.path}/difficulty_model.json'),
      ))));
      await settle(tester);

      // Starts bootstrap-only, with the Train-now action available.
      expect(
          tester
              .widget<Text>(find.byKey(const Key('learning-model-state')))
              .data,
          contains('Starter'));
      expect(find.byKey(const Key('learning-train-now')), findsOneWidget);

      await tapAndSettle(tester, find.byKey(const Key('learning-train-now')));
      await settleUntil(
          tester,
          () => (tester
                  .widget<Text>(find.byKey(const Key('learning-model-state')))
                  .data ??
              '')
              .contains('Trained 1×'));

      final state = tester
          .widget<Text>(find.byKey(const Key('learning-model-state')))
          .data!;
      expect(state, contains('Trained 1×'));
      expect(
          tester.widget<Text>(find.byKey(const Key('learning-model-loss'))).data,
          '0.500 → 0.300');
      expect(find.byKey(const Key('learning-train-error')), findsNothing);
      // Said once done.
      expect(find.text('Training finished.'), findsOneWidget);
      expect(find.byIcon(Icons.model_training), findsOneWidget);
    });

    testWidgets('train now failure surfaces an inline error', (tester) async {
      await tester.runAsync(() async {
        await store.addEvent(_event(1000));
      });
      tallViewport(tester);
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: OverviewScreen(
        store: store,
        model: _trainedModel(),
        trainer: _fakeTrainThrows,
        modelStore: DifficultyModelStore('${tmp.path}/difficulty_model.json'),
      ))));
      await settle(tester);

      await tapAndSettle(tester, find.byKey(const Key('learning-train-now')));
      await settleUntil(
          tester,
          () => find
              .byKey(const Key('learning-train-error'))
              .evaluate()
              .isNotEmpty);

      expect(
          tester
              .widget<Text>(find.byKey(const Key('learning-train-error')))
              .data,
          contains('trainer boom'));
      // The model state is unchanged — still bootstrap-only.
      expect(
          tester
              .widget<Text>(find.byKey(const Key('learning-model-state')))
              .data,
          contains('Starter'));
    });
  });
}

/// A reader that lists [count] kept NUIs without touching the filesystem.
class _KeptReader extends NuiReader {
  final int count;
  final NuiSeverity? severity;
  _KeptReader(this.count, {this.severity});

  @override
  Future<List<NuiSummary>> listNuis() async => [
        for (var i = 0; i < count; i++)
          NuiSummary(
            bundleName: '20260101T00000${i}Z-autodetected',
            timestamp: DateTime.utc(2026, 1, 1, 0, 0, i),
            trigger: NuiTrigger.autodetected,
            severity: severity,
          ),
      ];
}
