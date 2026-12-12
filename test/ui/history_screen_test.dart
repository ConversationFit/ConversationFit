import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:conversationfit/features/audio_capture/audio_buffer.dart';
import 'package:conversationfit/features/audio_capture/ring_buffer.dart';
import 'package:conversationfit/features/nuis/nui_reader.dart';
import 'package:conversationfit/features/nuis/nui_severity.dart';
import 'package:conversationfit/features/nuis/nui_writer.dart';
import 'package:conversationfit/features/nuis/session_recorder.dart';
import 'package:conversationfit/features/nuis/snippet_encoder.dart';
import 'package:conversationfit/features/nuis/snippet_player.dart';
import 'package:conversationfit/features/storage/analysis_store.dart';
import 'package:conversationfit/ui/history_screen.dart';

/// Same fake backend as test/ui/ui_test.dart and
/// test/ui/production_screen_test.dart.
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

AnalysisEvent _event(int ts, {bool difficulty = true, String? nuiRef}) =>
    AnalysisEvent(
      tsMillis: ts,
      difficulty: difficulty,
      freqSummaryDb: List<double>.filled(8, 20),
      nuiRef: nuiRef,
    );

/// Writes a stub file instead of encoding, so a session tree can be built
/// without the platform AAC channel.
class _StubEncoder implements SnippetEncoder {
  @override
  Future<EncodeResult> encodeToFile({
    required List<int> samples,
    required int sampleRateHz,
    required String outPathWithoutExtension,
  }) async {
    final path = '$outPathWithoutExtension.m4a';
    await File(path).writeAsBytes(List<int>.filled(64, 1), flush: true);
    return EncodeResult(path: path, format: EncodeResult.formatAac);
  }
}

/// Same convention as test/ui/ui_test.dart's settle(): widget tests run in
/// a FakeAsync zone, sqflite-FFI I/O completes on the real event loop, so
/// give it real time via runAsync then pump bounded frames.
Future<void> settle(WidgetTester tester) async {
  await tester
      .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 120)));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

/// The cycle index is a directory walk, so it lands a few awaits after the
/// first frame; assertions about it wait for the state they are about.
Future<void> settleUntil(WidgetTester tester, bool Function() condition,
    {Duration timeout = const Duration(seconds: 20)}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition() && DateTime.now().isBefore(deadline)) {
    await settle(tester);
  }
}

void main() {
  late Directory tmp;
  late AnalysisStore store;

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('history_screen_test_');
    store = AnalysisStore(
      backend: _FfiBackend(),
      keyProvider: () async => 'history-screen-test-key',
      path: '${tmp.path}/analysis.db',
    );
    await store.open();
  });

  tearDown(() async {
    await store.close();
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  Future<void> pumpScreen(WidgetTester tester) async {
    await tester.pumpWidget(MaterialApp(
      home: HistoryScreen(
        store: store,
        writer: NuiWriter(supportDirResolver: () async => tmp),
        reader: NuiReader(supportDirResolver: () async => tmp),
        sessionRecorder: SessionRecorder(
          supportDirResolver: () async => tmp,
          encoder: _StubEncoder(),
        ),
        playerFactory: StubSnippetPlayer.new,
      ),
    ));
    await settle(tester);
  }

  /// Records one cycle whose judged window ENDS at [windowEnd], the instant
  /// an analysis event of that cycle carries.
  Future<void> recordCycle(DateTime windowEnd) async {
    final recorder = SessionRecorder(
      supportDirResolver: () async => tmp,
      encoder: _StubEncoder(),
    );
    await recorder.beginSession(windowEnd.subtract(const Duration(minutes: 1)));
    await recorder.recordCycle(
      snippet: AudioSnippet(
        samples: List<int>.filled(1600, 3),
        sampleRateHz: 16000,
        capturedAt: windowEnd,
      ),
      windowStart: windowEnd.subtract(const Duration(seconds: 30)),
      windowEnd: windowEnd,
      outcome: SessionRecorder.outcomeClean,
      rawTranscript: 'guten abend',
      difficulty: false,
    );
    await recorder.drain();
  }

  // A tab with the count and the copy action on
  // one row, no sentence.
  testWidgets('the history tab counts cycles and offers Copy cycle log',
      (tester) async {
    await pumpScreen(tester);
    expect(
        tester.widget<Text>(find.byKey(const Key('cycle-log-header'))).data,
        'Cycles (0)');
    expect(find.byKey(const Key('export-button')), findsOneWidget);
    expect(find.byTooltip('Copy cycle log'), findsOneWidget);
    expect(find.byType(FloatingActionButton), findsNothing);
    expect(find.byType(AppBar), findsNothing);
    expect(find.text('No cycles yet.'), findsOneWidget);
  });

  // The row shows the measured level and no
  // environment.
  testWidgets('rows show the noise level, or that none was measured',
      (tester) async {
    await tester.runAsync(() async {
      await store.addEvent(AnalysisEvent(
        tsMillis: 1000,
        difficulty: true,
        freqSummaryDb: List<double>.filled(8, 20),
        rmsDbfs: -20,
        mic: 'Bluetooth headset (Jabra)',
      ));
      await store.addEvent(AnalysisEvent(
        tsMillis: 2000,
        difficulty: false,
        freqSummaryDb: List<double>.filled(8, 20),
      ));
      await store.addEvent(AnalysisEvent(
        tsMillis: 3000,
        difficulty: true,
        source: EventSource.user,
        freqSummaryDb: List<double>.filled(8, 20),
        rmsDbfs: -60,
      ));
    });
    await pumpScreen(tester);

    // "{outcome} · {noise}" in the NUIs list's source
    // words. The difficult events have no live bundle.
    // "Not saved" in the Insights words.
    expect(find.text('Found by the app · Not saved · Loud noise · '
            'Mic: Bluetooth headset (Jabra)'),
        findsOneWidget);
    expect(find.text('No NUI · Noise not measured · Mic: not recorded'), findsOneWidget);
    expect(find.text('Flagged by you · Not saved · Quiet · Mic: not recorded'),
        findsOneWidget);
    expect(find.textContaining('· NUI'), findsNothing);
    // No floating button, so no padding kept for one.
    expect(tester.widget<ListView>(find.byType(ListView)).padding, isNull);
    expect(find.byIcon(Icons.hearing), findsOneWidget);
    expect(find.byIcon(Icons.flag_outlined), findsOneWidget);
    // No NUI leaves the icon slot empty.
    expect(find.byIcon(Icons.remove), findsNothing);
    expect(find.byIcon(Icons.error_outline), findsNothing);
    // Greyed with its row, never the error colour.
    final icon = tester.widget<Icon>(find.byIcon(Icons.hearing));
    final theme = Theme.of(tester.element(find.byIcon(Icons.hearing)));
    expect(icon.color, theme.disabledColor);
    expect(icon.color, isNot(theme.colorScheme.error));
    // Rows that open nothing are disabled rows.
    for (final tile in tester.widgetList<ListTile>(find.byType(ListTile))) {
      expect(tile.enabled, isFalse);
    }
    expect(find.textContaining('Other'), findsNothing);
    // Nothing to open: no chevron.
    expect(find.byIcon(Icons.chevron_right), findsNothing);
  });

  // A gated cycle says why it has no transcript.
  testWidgets('gated rows say why there is no transcript', (tester) async {
    await tester.runAsync(() async {
      await store.addEvent(AnalysisEvent(
        tsMillis: 1000,
        difficulty: false,
        freqSummaryDb: List<double>.filled(8, 20),
        gateReason: GateReason.speechGated,
        rmsDbfs: -60,
      ));
      await store.addEvent(AnalysisEvent(
        tsMillis: 2000,
        difficulty: false,
        freqSummaryDb: List<double>.filled(8, 20),
        gateReason: GateReason.transcriptUnreliable,
        rmsDbfs: -60,
      ));
    });
    await pumpScreen(tester);

    expect(find.text('No transcript: under 2 s speech · Quiet · '
            'Mic: not recorded'),
        findsOneWidget);
    expect(find.text('No transcript: unreliable · Quiet · Mic: not recorded'), findsOneWidget);
    expect(find.textContaining('No NUI'), findsNothing);
  });

  // A saved NUI reads as on the NUIs list.
  testWidgets('a row with a saved NUI shows its difficulty', (tester) async {
    late String bundleName;
    await tester.runAsync(() async {
      final result = await NuiWriter(supportDirResolver: () async => tmp)
          .capture(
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
        rmsDbfs: -20,
        difficulty: true,
        snrSeries: const [],
        severity: NuiSeverity.high,
      );
      bundleName = result.bundleName;
      await store.addEvent(AnalysisEvent(
        tsMillis: DateTime.utc(2100, 1, 1, 15).millisecondsSinceEpoch,
        difficulty: true,
        freqSummaryDb: List<double>.filled(8, 20),
        rmsDbfs: -20,
        nuiRef: bundleName,
      ));
    });

    await pumpScreen(tester);
    final subtitle =
        find.text('Found by the app · Very hard · Loud noise · '
            'Mic: not recorded');
    await settleUntil(tester, () => subtitle.evaluate().isNotEmpty);

    expect(subtitle, findsOneWidget);
  });

  group('recorded-cycle playback', () {
    final windowEnd = DateTime.utc(2100, 1, 15, 12, 0, 10, 500);
    Finder chevron() => find.byIcon(Icons.chevron_right);

    testWidgets('an event matching a stored cycle opens with a chevron',
        (tester) async {
      await tester.runAsync(() async {
        await recordCycle(windowEnd);
        await store.addEvent(
            _event(windowEnd.millisecondsSinceEpoch, difficulty: false));
      });

      await pumpScreen(tester);
      await settleUntil(tester, () => chevron().evaluate().isNotEmpty);

      expect(chevron(), findsOneWidget);
      expect(
          find.descendant(
              of: find.byType(ListView), matching: find.byType(IconButton)),
          findsNothing);
    });

    testWidgets('an event with no stored cycle gets no chevron',
        (tester) async {
      await tester.runAsync(() async {
        await recordCycle(windowEnd);
        // One minute later: a real event, no recording of its own.
        await store.addEvent(_event(
            windowEnd.add(const Duration(minutes: 1)).millisecondsSinceEpoch));
      });

      await pumpScreen(tester);
      await settleUntil(tester,
          () => find.byType(ListTile).evaluate().isNotEmpty);
      await settle(tester);

      expect(chevron(), findsNothing);
      // Nothing to open: the row offers no tap at all.
      expect(tester.widget<ListTile>(find.byType(ListTile)).onTap, isNull);
    });

    testWidgets('a row with a live NUI reference opens the NUI first',
        (tester) async {
      await tester.runAsync(() async {
        await recordCycle(windowEnd);
        await store.addEvent(_event(windowEnd.millisecondsSinceEpoch,
            nuiRef: '21000115T120010Z-autodetected'));
      });

      await pumpScreen(tester);
      await settleUntil(tester, () => chevron().evaluate().isNotEmpty);

      expect(chevron(), findsOneWidget);
      expect(find.textContaining(RegExp(r'^Found by the app · ')),
          findsOneWidget);
      // A row that opens something is enabled.
      expect(tester.widget<ListTile>(find.byType(ListTile)).enabled, isTrue);
      expect(
          find.descendant(
              of: find.byType(ListView), matching: find.byType(IconButton)),
          findsNothing);
    });

    testWidgets('tapping the row opens the recorded cycle', (tester) async {
      await tester.runAsync(() async {
        await recordCycle(windowEnd);
        await store.addEvent(
            _event(windowEnd.millisecondsSinceEpoch, difficulty: false));
      });

      await pumpScreen(tester);
      await settleUntil(tester, () => chevron().evaluate().isNotEmpty);
      await tester.tap(find.byType(ListTile));
      await settleUntil(tester,
          () => find.byKey(const Key('cycle-window')).evaluate().isNotEmpty);

      expect(find.text('Recorded cycle'), findsOneWidget);
    });
  });
}
