import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:conversationfit/features/analysis/analysis_service.dart';
import 'package:conversationfit/features/audio_capture/ring_buffer.dart';
import 'package:conversationfit/features/nuis/nui_writer.dart';
import 'package:conversationfit/features/learning/difficulty_model.dart';
import 'package:conversationfit/features/settings/settings_service.dart';
import 'package:conversationfit/features/storage/analysis_store.dart';
import 'package:conversationfit/main.dart';
import 'package:conversationfit/features/nuis/nui_reader.dart';
import 'package:conversationfit/features/nuis/session_recorder.dart';
import 'package:conversationfit/ui/history_screen.dart';
import 'package:conversationfit/ui/nuis_screen.dart';
import 'package:conversationfit/ui/overview_screen.dart';
import 'package:conversationfit/ui/settings_screen.dart';

/// Widget tests for the
/// defaulted-constructor-param seams that let a flag be flipped per-test
/// while every production call site still reads the central const from
/// lib/features/settings/feature_flags.dart. Each test flips exactly one
/// flag off (OFF semantics are tested individually, not
/// as a cross-product) and asserts the gated surface is ABSENT from the
/// widget tree, not merely disabled, while sibling surfaces are unaffected.

/// Same fake FFI backend as test/ui/ui_test.dart and
/// test/ui/production_screen_test.dart — sqflite-FFI stands in for the
/// platform SQLCipher plugin so these widget tests run off-device.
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

AnalysisEvent _event(int ts, {double snr = 20}) => AnalysisEvent(
      tsMillis: ts,
      difficulty: true,
      freqSummaryDb: List<double>.filled(8, snr),
    );

/// Same real-time-then-pump convention as test/ui/ui_test.dart's `settle`:
/// sqflite-FFI I/O completes on the real event loop even inside a widget
/// test's FakeAsync zone.
Future<void> settle(WidgetTester tester) async {
  await tester
      .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 120)));
  await tester.pump();
}

void main() {
  group('shell tab + settings flags', () {
    testWidgets(
        'default HomeScreen shows all three tabs and the settings gear',
        (tester) async {
      await tester.pumpWidget(const MaterialApp(home: HomeScreen()));
      await tester.pump();

      expect(find.text('Insights'), findsOneWidget);
      expect(find.text('NUIs'), findsOneWidget);
      expect(find.text('Record'), findsOneWidget);
      expect(find.byKey(const Key('open-settings')), findsOneWidget);
    });

    testWidgets(
        'historyTab off renders only the remaining tabs, no controller-'
        'length mismatch', (tester) async {
      await tester.pumpWidget(
          const MaterialApp(home: HomeScreen(historyTab: false)));
      await tester.pump();

      expect(find.text('Insights'), findsOneWidget);
      expect(find.text('NUIs'), findsNothing);
      expect(find.text('Record'), findsOneWidget);
    });

    testWidgets('overviewTab off leaves Record + NUIs',
        (tester) async {
      await tester.pumpWidget(
          const MaterialApp(home: HomeScreen(overviewTab: false)));
      await tester.pump();

      expect(find.text('Insights'), findsNothing);
      expect(find.text('NUIs'), findsOneWidget);
      expect(find.text('Record'), findsOneWidget);
    });

    testWidgets('productionTab off leaves NUIs + Insights',
        (tester) async {
      await tester.pumpWidget(
          const MaterialApp(home: HomeScreen(productionTab: false)));
      await tester.pump();

      expect(find.text('Insights'), findsOneWidget);
      expect(find.text('NUIs'), findsOneWidget);
      expect(find.text('Record'), findsNothing);
    });

    testWidgets('tabs are text only and fill the width', (tester) async {
      await tester.pumpWidget(const MaterialApp(home: HomeScreen()));
      await tester.pump();

      final bar = tester.widget<TabBar>(find.byType(TabBar));
      expect(bar.isScrollable, isFalse);
      for (final tab in bar.tabs.cast<Tab>()) {
        expect(tab.icon, isNull);
      }
      expect([for (final t in bar.tabs.cast<Tab>()) t.text],
          ['Record', 'NUIs', 'History', 'Insights']);
    });

    testWidgets('system back on another tab returns to Record',
        (tester) async {
      await tester.pumpWidget(const MaterialApp(home: HomeScreen()));
      await tester.pump();
      final controller =
          DefaultTabController.of(tester.element(find.byType(TabBar)));

      // Tab bodies hold spinners, so pump past the tab animation instead
      // of settling.
      await tester.tap(find.text('Insights'));
      await tester.pump(const Duration(seconds: 1));
      expect(controller.index, 3);

      await tester.binding.handlePopRoute();
      await tester.pump(const Duration(seconds: 1));
      expect(controller.index, 0);
      expect(find.byType(HomeScreen), findsOneWidget);
      final scope = tester.widget<PopScope<Object?>>(
          find.byWidgetPredicate((w) => w is PopScope).first);
      expect(scope.canPop, isTrue);
    });

    testWidgets('settingsScreen off removes the gear icon', (tester) async {
      await tester.pumpWidget(
          const MaterialApp(home: HomeScreen(settingsScreen: false)));
      await tester.pump();

      expect(find.byKey(const Key('open-settings')), findsNothing);
    });
  });

  group('overview card flags', () {
    late Directory tmp;
    late AnalysisStore store;

    setUp(() async {
      tmp = Directory.systemTemp.createTempSync('feature_flag_overview_');
      store = AnalysisStore(
        backend: _FfiBackend(),
        keyProvider: () async => 'k',
        path: '${tmp.path}/analysis.db',
      );
      await store.open();
    });

    tearDown(() async {
      await store.close();
      tmp.deleteSync(recursive: true);
    });

    testWidgets(
        'overviewRecommendations off hides the recommendation card; '
        'Learning card still renders', (tester) async {
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: OverviewScreen(
        store: store,
        model: DifficultyModel.seeded(7),
        overviewRecommendations: false,
      ))));
      await settle(tester);

      // Empty store -> the only recommendation would be the 'All clear'
      // fallback card (see ui_test.dart's recommendation-rules group).
      expect(find.text('All clear'), findsNothing);
      expect(find.byKey(const Key('insights-nui-count')), findsOneWidget);
    });

    testWidgets('overviewRecommendations on shows the card', (tester) async {
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: OverviewScreen(
        store: store,
        model: DifficultyModel.seeded(7),
        overviewRecommendations: true,
      ))));
      await settle(tester);

      expect(find.text('All clear'), findsOneWidget);
    });

    testWidgets(
        'overviewFrequencyProfile off hides the EQ/HA block; other cards '
        'still render', (tester) async {
      await tester.runAsync(() async {
        for (var i = 0; i < 6; i++) {
          await store.addEvent(
              _event(1000 + i, snr: 8.0));
        }
      });
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: OverviewScreen(
        store: store,
        model: DifficultyModel.seeded(7),
        overviewFrequencyProfile: false,
      ))));
      await settle(tester);

      expect(find.text('Frequency profile'), findsNothing);
      expect(find.textContaining('EQ curve (mockup)'), findsNothing);
      expect(find.text('Hearing-aid adjustment simulation'), findsNothing);
      expect(find.byKey(const Key('insights-nui-count')), findsOneWidget);
    });

    testWidgets('overviewFrequencyProfile on shows the block',
        (tester) async {
      // Tall surface: the block sits below the recommendation cards.
      tester.view.physicalSize = const Size(800, 4200);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.runAsync(() async {
        for (var i = 0; i < 6; i++) {
          await store.addEvent(
              _event(1000 + i, snr: 8.0));
        }
      });
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: OverviewScreen(
                  store: store,
                  model: DifficultyModel.seeded(7),
                  overviewFrequencyProfile: true))));
      await settle(tester);

      expect(find.text('Frequency profile'), findsOneWidget);
    });

    testWidgets(
        'overviewLearningCard off hides the Learning card; other cards '
        'still render', (tester) async {
      await tester.runAsync(() async {
        for (var i = 0; i < 6; i++) {
          await store.addEvent(
              _event(1000 + i, snr: 8.0));
        }
      });
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: OverviewScreen(
        store: store,
        model: DifficultyModel.seeded(7),
        overviewFrequencyProfile: true,
        overviewLearningCard: false,
      ))));
      await settle(tester);

      expect(find.text('Learning'), findsNothing);
      expect(find.byKey(const Key('learning-privacy')), findsNothing);
      expect(find.text('Frequency profile'), findsOneWidget);
    });
  });

  group('production screen flags', () {
    late Directory tmp;
    late AnalysisStore store;
    late AnalysisService analysis;
    late SettingsService settings;

    setUp(() async {
      tmp = Directory.systemTemp.createTempSync('feature_flag_production_');
      store = AnalysisStore(
        backend: _FfiBackend(),
        keyProvider: () async => 'k',
        path: '${tmp.path}/analysis.db',
      );
      await store.open();
      analysis =
          AnalysisService(store: store, model: DifficultyModel.seeded(7));
      settings = SettingsService(
          supportDirResolver: () async =>
              Directory('${tmp.path}/settings')..createSync());
      // Saving on, the state these tests exercise.
      await settings.update((c) => c.copyWith(nuiPersistenceEnabled: true));
    });

    tearDown(() async {
      await store.close();
      tmp.deleteSync(recursive: true);
    });

    // The flag button itself shows only while recording, which these idle
    // screens never reach; no intro names it.
    Finder flagSentence() => find.textContaining('Flag NUI');

    testWidgets(
        'manualFlagging off shows the switch without a flag button',
        (tester) async {
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: ProductionScreen(
        analysis: analysis,
        settings: settings,
        manualFlagging: false,
      ))));
      await tester.pump();

      expect(find.byKey(const Key('manual-flag-button')), findsNothing);
      expect(find.byKey(const Key('capture-master-switch')), findsOneWidget);
      expect(flagSentence(), findsNothing);
    });

    testWidgets(
        'debugRunSnippet off removes the debug button and its rows; '
        'the switch unaffected', (tester) async {
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: ProductionScreen(
        analysis: analysis,
        settings: settings,
        debugRunSnippet: false,
      ))));
      await tester.pump();

      expect(find.text('Run snippet (debug)'), findsNothing);
      expect(find.byKey(const Key('snippet-result')), findsNothing);
      expect(find.byKey(const Key('capture-master-switch')), findsOneWidget);
      expect(find.byKey(const Key('manual-flag-button')), findsNothing);
    });

    // Shown while recording is off, disabled.
    testWidgets('run snippet shows disabled while recording is off',
        (tester) async {
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body:
                  ProductionScreen(analysis: analysis, settings: settings))));
      await tester.pump();

      final button = tester.widget<TextButton>(
        find.byKey(const Key('run-snippet-button')));
      expect(button.onPressed, isNull);
      expect(find.text('none yet'), findsWidgets);
      expect(find.text('Developer options'), findsNothing);
      expect(find.byKey(const Key('manual-flag-button')), findsNothing);
    });
  });

  group('NUIs tab export, cycle log and deletion flags', () {
    late Directory tmp;
    late AnalysisStore store;

    setUp(() async {
      tmp = Directory.systemTemp.createTempSync('feature_flag_history_');
      store = AnalysisStore(
        backend: _FfiBackend(),
        keyProvider: () async => 'k',
        path: '${tmp.path}/analysis.db',
      );
      await store.open();
    });

    tearDown(() async {
      await store.close();
      tmp.deleteSync(recursive: true);
    });

    Future<void> pumpNuis(WidgetTester tester) async {
      await tester.pumpWidget(MaterialApp(
          home: NuisScreen(
        store: store,
        reader: NuiReader(supportDirResolver: () async => tmp),
        writer: NuiWriter(supportDirResolver: () async => tmp),
      )));
      await settle(tester);
    }

    testWidgets('the NUIs tab has one export and no cycle log by default',
        (tester) async {
      // The export shows only with something to copy.
      await tester.runAsync(() async {
        await NuiWriter(supportDirResolver: () async => tmp).capture(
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
      });
      await pumpNuis(tester);
      for (var i = 0; i < 50 && find.byType(ListTile).evaluate().isEmpty; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump();
      }

      // The study-team copy lives in Settings > Data.
      expect(find.byKey(const Key('snapshot-export-button')), findsNothing);
      expect(find.byKey(const Key('export-button')), findsNothing);
      expect(find.byKey(const Key('cycle-log-button')), findsNothing);
      expect(find.byKey(const Key('wipe-button')), findsNothing);
    });

    testWidgets('historyExport off removes BOTH exports: the flag '
        'guarantees nothing copies data out of the app-private store',
        (tester) async {
      final settings = SettingsService(supportDirResolver: () async => tmp);
      await tester.pumpWidget(MaterialApp(
          home: SettingsScreen(
        service: settings,
        sessionRecorder: SessionRecorder(supportDirResolver: () async => tmp),
        nuiReader: NuiReader(supportDirResolver: () async => tmp),
        historyExport: false,
      )));
      await settle(tester);
      expect(find.byKey(const Key('snapshot-export-button')), findsNothing);

      await tester.pumpWidget(MaterialApp(
          home: HistoryScreen(
        store: store,
        writer: NuiWriter(supportDirResolver: () async => tmp),
        historyExport: false,
      )));
      await settle(tester);
      expect(find.byKey(const Key('export-button')), findsNothing);
    });

    testWidgets('historyExport on (default) shows the cycle log export',
        (tester) async {
      await tester.pumpWidget(MaterialApp(
          home: HistoryScreen(
        store: store,
        writer: NuiWriter(supportDirResolver: () async => tmp),
      )));
      await settle(tester);

      expect(find.byKey(const Key('export-button')), findsOneWidget);
    });

    testWidgets('dataDeletion off removes "Delete all data" from Settings',
        (tester) async {
      final settings = SettingsService(supportDirResolver: () async => tmp);
      final sessions = SessionRecorder(supportDirResolver: () async => tmp);
      tester.view.physicalSize = const Size(800, 4200);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(MaterialApp(
          home: SettingsScreen(
        service: settings,
        sessionRecorder: sessions,
        onDeleteAllData: () async {},
        dataDeletion: false,
      )));
      await settle(tester);
      expect(find.byKey(const Key('delete-all-data')), findsNothing);

      await tester.pumpWidget(MaterialApp(
          home: SettingsScreen(
        key: const Key('again'),
        service: settings,
        sessionRecorder: sessions,
        onDeleteAllData: () async {},
      )));
      await settle(tester);
      expect(find.byKey(const Key('delete-all-data')), findsOneWidget);
    });
  });

  group('settings section flags', () {
    late Directory tmp;
    late SettingsService service;

    setUp(() async {
      tmp = Directory.systemTemp.createTempSync('feature_flag_settings_');
      service = SettingsService(supportDirResolver: () async => tmp);
      // Saving on, the state these tests exercise.
      await service.update((c) => c.copyWith(nuiPersistenceEnabled: true));
    });

    tearDown(() {
      tmp.deleteSync(recursive: true);
    });

    /// Tall surface — same rationale as test/ui/settings_screen_test.dart's
    /// pumpScreen(): the settings list is longer than the default test
    /// viewport, which would leave the tail end unbuilt/offstage.
    Future<void> pumpSettings(
      WidgetTester tester, {
      bool settingsCaptureSection = true,
      bool settingsModelsSection = true,
      bool settingsPrivacySection = true,
      bool settingsAboutSection = true,
    }) async {
      tester.view.physicalSize = const Size(800, 2600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      // Pumped on the real event loop: reading a stored file takes more real
      // I/O hops than one settle lets through.
      await tester.runAsync(() async {
        await tester.pumpWidget(MaterialApp(
            home: SettingsScreen(
          service: service,
          settingsCaptureSection: settingsCaptureSection,
          settingsModelsSection: settingsModelsSection,
          settingsPrivacySection: settingsPrivacySection,
          settingsAboutSection: settingsAboutSection,
        )));
        await Future<void>.delayed(const Duration(milliseconds: 300));
      });
      await settle(tester);
    }

    /// One field per group.
    Finder capture() => find.byKey(const Key('settings-rolling-window'));
    Finder models() => find.byKey(const Key('settings-stt-model'));
    Finder privacy() => find.byKey(const Key('settings-persistence-toggle'));

    testWidgets('settingsCaptureSection off hides the capture fields only',
        (tester) async {
      await pumpSettings(tester, settingsCaptureSection: false);

      expect(capture(), findsNothing);
      expect(models(), findsOneWidget);
      expect(privacy(), findsOneWidget);
    });

    testWidgets('settingsModelsSection off hides the model fields only',
        (tester) async {
      await pumpSettings(tester, settingsModelsSection: false);

      expect(capture(), findsOneWidget);
      expect(models(), findsNothing);
      expect(privacy(), findsOneWidget);
    });

    testWidgets('settingsPrivacySection off hides the privacy fields only',
        (tester) async {
      await pumpSettings(tester, settingsPrivacySection: false);

      expect(capture(), findsOneWidget);
      expect(models(), findsOneWidget);
      expect(privacy(), findsNothing);
      expect(find.byKey(const Key('settings-max-nuis')), findsNothing);
    });

    testWidgets('all three groups on (default) render', (tester) async {
      await pumpSettings(tester);

      expect(capture(), findsOneWidget);
      expect(models(), findsOneWidget);
      expect(privacy(), findsOneWidget);
      expect(find.byKey(const Key('settings-version')), findsOneWidget);
    });

    // The About section has its own flag.
    testWidgets('settingsAboutSection off removes About only',
        (tester) async {
      await pumpSettings(tester, settingsAboutSection: false);

      expect(find.text('About'), findsNothing);
      expect(find.byKey(const Key('settings-version')), findsNothing);
      expect(privacy(), findsOneWidget);
    });
  });
}
