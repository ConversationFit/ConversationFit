import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:conversationfit/features/audio_capture/audio_buffer.dart';
import 'package:conversationfit/features/audio_capture/ring_buffer.dart';
import 'package:conversationfit/features/nuis/cycle_flagger.dart';
import 'package:conversationfit/features/nuis/nui_reader.dart';
import 'package:conversationfit/features/nuis/nui_severity.dart';
import 'package:conversationfit/features/nuis/nui_transcription_service.dart';
import 'package:conversationfit/features/nuis/nui_writer.dart';
import 'package:conversationfit/features/nuis/pending_review_runner.dart';
import 'package:conversationfit/features/nuis/snippet_player.dart';
import 'package:conversationfit/features/nuis/session_recorder.dart';
import 'package:conversationfit/features/nuis/snippet_encoder.dart';
import 'package:conversationfit/features/nuis/transcript_log.dart';
import 'package:conversationfit/features/settings/app_settings.dart';
import 'package:conversationfit/features/storage/analysis_store.dart';
import 'package:conversationfit/ui/format.dart';
import 'package:conversationfit/ui/nuis_screen.dart';

/// Widget-test double for [NuiTranscriptionService]: [transcribeBundle] only needs to satisfy the public
/// surface — [NuiTranscriptionService]'s other members are private to
/// its own library, so `implements` here doesn't need to fake decode/STT/
/// filesystem plumbing. Each call gets its own [Completer] the test drives
/// directly, so a test controls exactly when "transcription finishes" —
/// including never, to observe the pending/progress state.
class _StubTranscriptionService implements NuiTranscriptionService {
  final List<String> calls = [];
  final List<Completer<String>> completers = [];

  /// Cycle runs: the directory asked for; the
  /// stub writes the review file itself and answers its body.
  final List<String> cycleCalls = [];

  /// On-demand Turbo runs: whether the model is on the device, the bundles
  /// asked for, and an optional failure.
  bool turboStaged = true;
  final List<String> turboCalls = [];
  Object? turboFailure;

  @override
  Future<bool> isTurboModelStaged() async => turboStaged;

  @override
  Future<String> transcribeBundleWithTurbo(String bundleName,
      {void Function(int received, int? total)? onDownload}) async {
    turboCalls.add(bundleName);
    onDownload?.call(0, null);
    if (turboFailure != null) throw turboFailure!;
    return '[0:00–0:02] turbo words\n';
  }

  @override
  Future<String> transcribeCycleWithTurbo({
    required String cycleDirPath,
    required String audioPath,
    required String audioFormat,
    void Function(int received, int? total)? onDownload,
    int? threads,
  }) =>
      throw UnimplementedError();

  @override
  Future<String> transcribeCycle({
    required String cycleDirPath,
    required String audioPath,
    required String audioFormat,
    int? threads,
  }) async {
    cycleCalls.add(cycleDirPath);
    await File('$cycleDirPath/review_transcript.txt')
        .writeAsString('# transcribed from audio: small-q5_1 x\n'
            '[0:00–0:02] synthetic words\n');
    return '[0:00–0:02] synthetic words';
  }

  @override
  Future<String> transcribeBundle(String bundleName, {int? threads}) {
    calls.add(bundleName);
    final completer = Completer<String>();
    completers.add(completer);
    return completer.future;
  }
}

/// Seconds off the `m:ss` tail of the transcribing progress line. Read as a
/// delta rather than pinned to an absolute start: opening the detail screen
/// already pumps the test clock by an amount the assertions must not depend on.
int _progressElapsedSeconds(WidgetTester tester) {
  final text = tester
      .widget<Text>(find.byKey(const Key('transcript-progress-line')))
      .data!;
  final match = RegExp(r'(\d+):([0-5]\d)\)$').firstMatch(text);
  expect(match, isNotNull, reason: 'progress line was "$text"');
  return int.parse(match!.group(1)!) * 60 + int.parse(match.group(2)!);
}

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

/// Same convention as test/ui/ui_test.dart's local settle(): widget tests
/// run in a FakeAsync zone, sqflite-FFI/dart:io I/O completes on the real
/// event loop, so give it real time via runAsync then pump bounded frames.
/// Scrolls the open "Snapshot" section of the NUI review into view.
Future<void> expandTechnicalDetails(WidgetTester tester) async {
  await tester.ensureVisible(find.text('Snapshot'));
  await settle(tester);
}

Future<void> settle(WidgetTester tester) async {
  await tester
      .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 120)));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

Future<void> settleUntil(WidgetTester tester, bool Function() condition,
    {Duration timeout = const Duration(seconds: 3)}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition() && DateTime.now().isBefore(deadline)) {
    await settle(tester);
  }
}

SpanRead _span() => SpanRead(
      samples: List<int>.generate(10, (i) => i),
      sampleRateHz: 16000,
      requestedOffset: Duration.zero,
      requestedLength: const Duration(seconds: 30),
      coveredOffset: Duration.zero,
      coveredLength: const Duration(seconds: 10),
      clamped: false,
    );

void main() {
  // The copied text reads plainly first,
  // with an absolute day, and still carries the complete JSON.
  test('copied text puts one readable line per NUI before the JSON', () {
    final found = NuiSummary(
        bundleName: 'a',
        timestamp: DateTime(2100, 1, 2, 12, 34),
        trigger: NuiTrigger.autodetected,
        rmsDbfs: -20,
        severity: NuiSeverity.high);
    final flagged = NuiSummary(
        bundleName: 'b',
        timestamp: DateTime(2100, 1, 1, 2, 46),
        trigger: NuiTrigger.manualflag,
        rmsDbfs: -40,
        severity: NuiSeverity.high);
    expect(
        snapshotExportText([found, flagged], '[]'),
        '2100-01-02 12:34 · Found by the app · Very hard to follow · '
        'Loud noise\n'
        '2100-01-01 02:46 · Flagged by you · Some noise\n'
        '\n'
        'Measurements (JSON):\n'
        '[]');
    // What is copied and what never is.
    expect(snapshotExportNote(2),
        '2 saved NUIs: date, time, noise, difficulty, measurements. No audio, no words.');
    expect(snapshotExportNote(1), contains('1 saved NUI:'));
  });

  late Directory tmp;
  late AnalysisStore store;
  late NuiWriter writer;
  late NuiReader reader;

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('NUIs_screen_test');
    store = AnalysisStore(
      backend: _FfiBackend(),
      keyProvider: () async => 'nuis-key',
      path: '${tmp.path}/analysis.db',
    );
    await store.open();
    writer = NuiWriter(supportDirResolver: () async => tmp);
    reader = NuiReader(supportDirResolver: () async => tmp);
  });

  tearDown(() async {
    await store.close();
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  /// Writes a real bundle via [NuiWriter] (the encoder falls back to
  /// WAV — no platform channel is registered in the widget-test harness)
  /// and returns its bundle name.
  Future<String> seedNui({
    required DateTime at,
    NuiTrigger trigger = NuiTrigger.autodetected,
    double? rmsDbfs,
    List<List<double>> snrSeries = const [
      [1, 2, 3, 4, 5, 6, 7, 8]
    ],
    List<TranscriptLine> transcriptLines = const [],
    DateTime? markedStart,
    DateTime? markedEnd,
    String? fullTranscript,
    NuiDecision? decision,
    NuiSeverity? severity,
    bool difficulty = true,
    String? mic,
  }) async {
    // [at] names the bundle: the directory timestamp is the `pointOfTime`
    // passed below, so the writer needs no clock of its own.
    final atClock = NuiWriter(supportDirResolver: () async => tmp);
    final result = await atClock.capture(
      trigger: trigger,
      span: _span(),
      pointOfTime: at,
      transcriptLines: transcriptLines,
      rmsDbfs: rmsDbfs,
      difficulty: difficulty,
      snrSeries: snrSeries,
      markedStart: markedStart,
      markedEnd: markedEnd,
      decision: decision,
      severity: severity,
      mic: mic,
    );
    if (fullTranscript != null) {
      // Stand in for a bundle already reviewed once: a full (transcribed-
      // from-audio) transcript, whose lines carry the audio-relative
      // `[m:ss–m:ss]` stamps the marker matches against. Also stops the
      // detail screen from auto-running transcription.
      await File('${result.bundleDirPath}/transcript.txt').writeAsString(
        '# transcribed from audio: small-q5_1 2100-01-02T01:00:00.000Z\n'
        '$fullTranscript',
      );
    }
    return result.bundleName;
  }

  group('transcript display lines', () {
    test('a review line keeps its start offset and its span', () {
      final lines = transcriptDisplayLines('[0:01–0:03] Hä? Was hast du gesagt?',
          provisional: false);
      expect(lines.single.text, 'Hä? Was hast du gesagt?');
      expect(lines.single.offset, const Duration(seconds: 1));
      expect(lines.single.span,
          (const Duration(seconds: 1), const Duration(seconds: 3)));
    });

    test('a quick line without an audio start keeps only its text', () {
      final lines = transcriptDisplayLines(
          '2100-01-02T00:59:51.000Z hello\nno stamp here',
          provisional: true);
      expect([for (final l in lines) (l.text, l.offset)],
          [('hello', null), ('no stamp here', null)]);
    });

    test('the audio start is the point of time minus the window end', () {
      expect(
          bundleAudioStart({'point_of_time': '2100-01-02T01:00:00.000Z'},
              const MarkedWindow(
                  start: Duration(seconds: 6), end: Duration(seconds: 10))),
          DateTime.utc(2100, 1, 2, 0, 59, 50));
      expect(
          bundleAudioStart({'point_of_time': '2100-01-02T01:00:00.000Z'}, null),
          isNull);
    });
  });

  testWidgets('list renders NUI summaries newest-first', (tester) async {
    late String older, newer;
    await tester.runAsync(() async {
      older = await seedNui(at: DateTime.utc(2100, 1, 2, 1, 0, 0));
      newer = await seedNui(
        at: DateTime.utc(2100, 1, 2, 2, 0, 0),
        trigger: NuiTrigger.manualflag,
        rmsDbfs: -40,
      );
    });

    await tester.pumpWidget(MaterialApp(
        home: NuisScreen(store: store, reader: reader, writer: writer)));
    await settleUntil(
        tester, () => find.byKey(Key('NUI-$newer')).evaluate().isNotEmpty);

    expect(find.byKey(Key('NUI-$older')), findsOneWidget);
    expect(find.byKey(Key('NUI-$newer')), findsOneWidget);
    expect(
        tester.getTopLeft(find.byKey(Key('NUI-$newer'))).dy,
        lessThan(tester.getTopLeft(find.byKey(Key('NUI-$older'))).dy));
    // The level when one is stored, nothing otherwise.
    expect(find.text('Flagged by you · Some noise'), findsOneWidget);
    expect(
        find.descendant(
            of: find.byKey(Key('NUI-$older')),
            matching: find.text('Found by the app')),
        findsOneWidget);
  });

  // Plain row wording, formatted time, the term
  // explained once, and the review-progress line moved here from History.
  testWidgets('rows name the trigger in plain words under a formatted time',
      (tester) async {
    final at = DateTime.utc(2100, 1, 2, 2, 0, 0);
    late String manual, auto;
    await tester.runAsync(() async {
      manual = await seedNui(at: at, trigger: NuiTrigger.manualflag);
      auto = await seedNui(at: DateTime.utc(2100, 1, 2, 1, 0, 0));
    });

    await tester.pumpWidget(MaterialApp(
        home: NuisScreen(store: store, reader: reader, writer: writer)));
    await settleUntil(
        tester, () => find.byKey(Key('NUI-$manual')).evaluate().isNotEmpty);

    // A count header; flag and ear icons, a chevron.
    expect(find.textContaining('NUI = '), findsNothing);
    expect(find.text('Saved NUIs (2)'), findsOneWidget);
    // No action beside the count.
    expect(find.byKey(const Key('snapshot-export-button')), findsNothing);
    expect(
        find.descendant(
            of: find.byKey(Key('NUI-$manual')),
            matching: find.text('Flagged by you')),
        findsOneWidget);
    expect(
        find.descendant(
            of: find.byKey(Key('NUI-$manual')),
            matching: find.byIcon(Icons.flag_outlined)),
        findsOneWidget);
    expect(
        find.descendant(
            of: find.byKey(Key('NUI-$auto')),
            matching: find.text('Found by the app')),
        findsOneWidget);
    expect(
        find.descendant(
            of: find.byKey(Key('NUI-$auto')),
            matching: find.byIcon(Icons.hearing)),
        findsOneWidget);
    expect(find.byIcon(Icons.chevron_right), findsNWidgets(2));
    expect(find.text(formatRelativeStamp(at)), findsOneWidget);
  });

  testWidgets('row titles read ISO date and 24-hour time, also with the '
      'device 12-hour setting', (tester) async {
    final at = DateTime.now();
    late String name;
    await tester.runAsync(() async {
      name = await seedNui(at: at);
    });
    final l = NuiReader.timestampOf(name).toLocal();
    String two(int v) => v.toString().padLeft(2, '0');

    await tester.pumpWidget(MaterialApp(
        home: MediaQuery(
            data: const MediaQueryData(alwaysUse24HourFormat: false),
            child: NuisScreen(store: store, reader: reader, writer: writer))));
    await settleUntil(
        tester, () => find.byKey(Key('NUI-$name')).evaluate().isNotEmpty);
    expect(
        find.text('${l.year}-${two(l.month)}-${two(l.day)} '
            '${two(l.hour)}:${two(l.minute)}'),
        findsOneWidget);
  });

  test('stamps read yyyy-MM-dd HH:mm, never a relative word or AM/PM', () {
    expect(formatRelativeStamp(DateTime(2100, 1, 2, 0, 1)),
        '2100-01-02 00:01');
    expect(formatRelativeStamp(DateTime(2100, 1, 2, 0, 5)),
        '2100-01-02 00:05');
    expect(formatRelativeStamp(DateTime(2100, 1, 2, 13, 2, 40),
            seconds: true),
        '2100-01-02 13:02:40');
    expect(formatDayStamp(DateTime(2100, 1, 3, 12, 0)), '2100-01-03 12:00');
    expect(formatDay(DateTime(2100, 1, 3, 12, 0)), '2100-01-03');
  });

  testWidgets('the empty list says how NUIs arrive',
      (tester) async {
    var openedRecord = 0;
    await tester.pumpWidget(MaterialApp(
        home: NuisScreen(
            store: store,
            reader: reader,
            writer: writer,
            onOpenRecord: () => openedRecord++)));
    await settleUntil(tester,
        () => find.byKey(const Key('nuis-empty')).evaluate().isNotEmpty);

    expect(
        find.text('No saved NUIs yet.'),
        findsOneWidget);
    // No count header over an empty list, no copy action, and a way to
    // Record.
    expect(find.byKey(const Key('nuis-header')), findsNothing);
    expect(find.byKey(const Key('snapshot-export-button')), findsNothing);
    expect(find.byIcon(Icons.content_copy), findsNothing);
    expect(find.widgetWithText(TextButton, 'Cycle log'), findsNothing);
    expect(tester.getTopLeft(find.byKey(const Key('nuis-empty'))).dx, 16);
    await tester.tap(find.byKey(const Key('nuis-go-to-record')));
    expect(openedRecord, 1);
    expect(tester.getTopLeft(find.text('Go to Record')).dx, 16);
  });

  testWidgets('a failed load reads plainly and shows no exception text',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
        home: NuisScreen(
            store: store,
            reader: NuiReader(
                supportDirResolver: () async => throw StateError('boom')),
            writer: writer)));
    await settleUntil(tester,
        () => find.byKey(const Key('load-error')).evaluate().isNotEmpty);

    expect(find.text('Could not load your data. Pull to retry.'),
        findsOneWidget);
    expect(find.textContaining('boom'), findsNothing);
  });

  group('review progress line',
      () {
    Future<void> pumpWith(
        WidgetTester tester, ValueListenable<ReviewProgress>? progress) async {
      await tester.pumpWidget(MaterialApp(
          home: NuisScreen(
              store: store,
              reader: reader,
              writer: writer,
              reviewProgress: progress)));
      await settleUntil(tester,
          () => find.byKey(const Key('nuis-empty')).evaluate().isNotEmpty);
    }

    testWidgets('no progress line when reviewProgress is not wired',
        (tester) async {
      await pumpWith(tester, null);
      expect(find.byKey(const Key('review-progress-line')), findsNothing);
    });

    testWidgets('the line shows the running text, advances with done, and '
        'disappears once idle', (tester) async {
      final progress = ValueNotifier<ReviewProgress>(
        const ReviewProgress(running: true, total: 3, done: 0, current: 'x'),
      );
      addTearDown(progress.dispose);

      await pumpWith(tester, progress);
      expect(find.text('Transcribing stored recordings: 1 of 3'),
          findsOneWidget);

      progress.value =
          const ReviewProgress(running: true, total: 3, done: 1, current: 'y');
      await tester.pump();
      expect(find.text('Transcribing stored recordings: 2 of 3'),
          findsOneWidget);

      // The flip to idle reloads the list, which redraws without the line.
      progress.value = ReviewProgress.idle;
      await settleUntil(tester,
          () => find.byKey(const Key('review-progress-line')).evaluate().isEmpty);
      expect(find.byKey(const Key('review-progress-line')), findsNothing);
    });

    testWidgets(
        'the list reloads once the pass flips from running to idle, not '
        'before', (tester) async {
      final progress = ValueNotifier<ReviewProgress>(
        const ReviewProgress(running: true, total: 1, done: 0, current: 'x'),
      );
      addTearDown(progress.dispose);

      await pumpWith(tester, progress);
      late String name;
      await tester.runAsync(() async {
        name = await seedNui(at: DateTime.utc(2100, 1, 2, 1, 0, 0));
      });
      await tester.pump();
      expect(find.byKey(const Key('nuis-empty')), findsOneWidget,
          reason: 'no reload yet, the pass is still running');

      progress.value = ReviewProgress.idle;
      await settleUntil(
          tester, () => find.byKey(Key('NUI-$name')).evaluate().isNotEmpty);
      expect(find.byKey(Key('NUI-$name')), findsOneWidget);
    });
  });

  testWidgets('severity shows as a tag in the list and the detail',
      (tester) async {
    late String tagged, untagged;
    await tester.runAsync(() async {
      tagged = await seedNui(
          at: DateTime.utc(2100, 1, 2, 2, 0, 0),
          severity: NuiSeverity.high);
      untagged = await seedNui(at: DateTime.utc(2100, 1, 2, 1, 0, 0));
    });

    await tester.pumpWidget(MaterialApp(
        home: NuisScreen(store: store, reader: reader, writer: writer)));
    await settleUntil(
        tester, () => find.byKey(Key('NUI-$tagged')).evaluate().isNotEmpty);

    expect(
        tester
            .widget<Text>(find.byKey(Key('nui-subtitle-$tagged')))
            .data,
        'Found by the app · Very hard');
    expect(
        tester
            .widget<Text>(find.byKey(Key('nui-subtitle-$untagged')))
            .data,
        'Found by the app');

    await tester.pumpWidget(MaterialApp(
        home: NuiDetailScreen(
      bundleName: tagged,
      store: store,
      reader: reader,
      writer: writer,
      playerFactory: StubSnippetPlayer.new,
      transcriptionService: _StubTranscriptionService(),
      nuiReviewTranscription: false,
    )));
    await settleUntil(tester,
        () => find.byKey(const Key('nui-detail-tags')).evaluate().isNotEmpty);
    // Unlabelled, in the list's words, under the player and above the
    // caption.
    expect(tester.widget<Text>(find.byKey(const Key('nui-detail-tags'))).data,
        'Very hard to follow · Mic: not recorded');
    final tags = tester.getRect(find.byKey(const Key('nui-detail-tags')));
    final seek = tester.getRect(find.byKey(const Key('nui-seek')));
    expect(tags.top, greaterThanOrEqualTo(seek.bottom));
    expect(tags.bottom,
        lessThanOrEqualTo(
            tester.getRect(find.byKey(const Key('nui-marker-caption'))).top));
    // Time labels in tabular figures, the snapshot
    // under a plain heading.
    expect(
        tester
            .widget<Text>(find.byKey(const Key('nui-total-time')))
            .style
            ?.fontFeatures,
        contains(const FontFeature.tabularFigures()));
    final details =
        tester.widget<Text>(find.byKey(const Key('nui-technical-details')));
    expect(details.data, 'Snapshot');
    expect(find.byType(ExpansionTile), findsNothing);
  });

  testWidgets('a manual flag shows no difficulty in the list',
      (tester) async {
    late String manual;
    await tester.runAsync(() async {
      manual = await seedNui(
          at: DateTime.utc(2100, 1, 2, 2, 0, 0),
          trigger: NuiTrigger.manualflag,
          severity: NuiSeverity.high,
          rmsDbfs: -40);
    });

    await tester.pumpWidget(MaterialApp(
        home: NuisScreen(store: store, reader: reader, writer: writer)));
    await settleUntil(
        tester, () => find.byKey(Key('NUI-$manual')).evaluate().isNotEmpty);

    expect(
        tester.widget<Text>(find.byKey(Key('nui-subtitle-$manual'))).data,
        'Flagged by you · Some noise');
  });

  testWidgets('a bundle without severity or mic shows only the mic line',
      (tester) async {
    late String bundleName;
    await tester.runAsync(() async {
      bundleName = await seedNui(at: DateTime.utc(2100, 1, 2, 1, 0, 0));
    });

    await tester.pumpWidget(MaterialApp(
        home: NuiDetailScreen(
      bundleName: bundleName,
      store: store,
      reader: reader,
      writer: writer,
      playerFactory: StubSnippetPlayer.new,
      transcriptionService: _StubTranscriptionService(),
      nuiReviewTranscription: false,
    )));
    await settleUntil(tester,
        () => find.byKey(const Key('nui-play')).evaluate().isNotEmpty);

    // The microphone is always on the line.
    expect(tester.widget<Text>(find.byKey(const Key('nui-detail-tags'))).data,
        'Mic: not recorded');
    expect(find.textContaining('Severity'), findsNothing);
  });

  testWidgets('a bundle with its mic names it on the facts line',
      (tester) async {
    late String bundleName;
    await tester.runAsync(() async {
      bundleName = await seedNui(
          at: DateTime.utc(2100, 1, 2, 1, 0, 0),
          rmsDbfs: -40,
          mic: 'hearing aid (Phonak)');
    });

    await tester.pumpWidget(MaterialApp(
        home: NuiDetailScreen(
      bundleName: bundleName,
      store: store,
      reader: reader,
      writer: writer,
      playerFactory: StubSnippetPlayer.new,
      transcriptionService: _StubTranscriptionService(),
      nuiReviewTranscription: false,
    )));
    await settleUntil(tester,
        () => find.byKey(const Key('nui-detail-tags')).evaluate().isNotEmpty);
    expect(tester.widget<Text>(find.byKey(const Key('nui-detail-tags'))).data,
        'Some noise · Mic: hearing aid (Phonak)');
  });

  testWidgets('old env keys are not shown; the detail names the level',
      (tester) async {
    late String old;
    await tester.runAsync(() async {
      old = await seedNui(at: DateTime.utc(2100, 1, 2, 1, 0, 0));
      final file =
          File('${tmp.path}/${NuiWriter.nuisDirName}/$old/snapshot.json');
      final json = jsonDecode(await file.readAsString())
          as Map<String, dynamic>
        ..['env_label'] = 'Telefon'
        ..['env_source'] = 'user'
        ..['rms_dbfs'] = -20;
      await file.writeAsString(jsonEncode(json));
    });

    await tester.pumpWidget(MaterialApp(
        home: NuisScreen(store: store, reader: reader, writer: writer)));
    await settleUntil(
        tester, () => find.byKey(Key('NUI-$old')).evaluate().isNotEmpty);

    expect(find.text('Found by the app · Loud noise'), findsOneWidget);
    expect(find.textContaining('Telefon'), findsNothing);
    expect(find.textContaining('Phone'), findsNothing);

    await tester.tap(find.byKey(Key('NUI-$old')));
    await settleUntil(tester,
        () => find.text('Loud noise · Mic: not recorded').evaluate().isNotEmpty);
    // The noise word says what it is, no label.
    expect(find.text('Loud noise · Mic: not recorded'), findsOneWidget);
    expect(find.textContaining('Noise level'), findsNothing);
    expect(find.textContaining('Environment'), findsNothing);
  });

  testWidgets('reconcile-on-load nulls a store ref whose bundle is gone',
      (tester) async {
    late String bundleName;
    await tester.runAsync(() async {
      bundleName = await seedNui(at: DateTime.utc(2100, 1, 2, 1, 0, 0));
      await store.addEvent(AnalysisEvent(
        tsMillis: 1000,
        difficulty: true,
        freqSummaryDb: List<double>.filled(8, 20),
        nuiRef: bundleName,
      ));
      // Bundle vanished without the ref being nulled — the crash-order case
      // the reconciliation sweep exists for.
      await Directory('${tmp.path}/incidents/$bundleName')
          .delete(recursive: true);
    });

    await tester.pumpWidget(MaterialApp(
        home: NuisScreen(store: store, reader: reader, writer: writer)));
    await settleUntil(tester,
        () => find.byKey(const Key('nuis-empty')).evaluate().isNotEmpty);

    final events = await tester.runAsync(store.events);
    expect(events!.single.nuiRef, isNull);
  });

  /// Reads the play/pause icon of the transport row's play button.
  IconData playIcon(WidgetTester tester) =>
      ((tester.widget(find.byKey(const Key('nui-play'))) as IconButton)
              .icon as Icon)
          .icon!;

  testWidgets('detail shows transcript and SNR values', (tester) async {
    late String bundleName;
    await tester.runAsync(() async {
      bundleName = await seedNui(
        at: DateTime.utc(2100, 1, 2, 1, 0, 0),
        transcriptLines: [
          // Audio window [9:59:45, 9:59:55]: start, end, text.
          TranscriptLine(DateTime.utc(2100, 1, 2, 0, 59, 45),
              DateTime.utc(2100, 1, 2, 0, 59, 55), 'hello there'),
        ],
        snrSeries: const [
          [1.2, 2, 3, 4, 5, 6, 7, 8]
        ],
      );
    });

    await tester.pumpWidget(MaterialApp(
        home: NuisScreen(
      store: store,
      reader: reader,
      writer: writer,
      playerFactory: StubSnippetPlayer.new,
      // Never resolves — this test only cares that the provisional text
      // stays visible while a run is pending, not the transcription flow.
      transcriptionService: _StubTranscriptionService(),
    )));
    await settleUntil(tester,
        () => find.byKey(Key('NUI-$bundleName')).evaluate().isNotEmpty);

    await tester.tap(find.byKey(Key('NUI-$bundleName')));
    await settleUntil(
        tester, () => find.byKey(const Key('nui-play')).evaluate().isNotEmpty);

    expect(find.textContaining('hello there'), findsOneWidget);
    // Open, not collapsed.
    expect(find.text('Snapshot'), findsOneWidget);
    expect(find.textContaining('1.2'), findsOneWidget);
  });

  testWidgets(
      'transport row: icon toggles play/pause/resume, drag seeks, completed '
      'resets, play-after-completed restarts', (tester) async {
    late String bundleName;
    await tester.runAsync(() async {
      bundleName = await seedNui(at: DateTime.utc(2100, 1, 2, 1, 0, 0));
    });

    late StubSnippetPlayer stub;
    await tester.pumpWidget(MaterialApp(
        home: NuisScreen(
      store: store,
      reader: reader,
      writer: writer,
      playerFactory: () => stub = StubSnippetPlayer(),
      transcriptionService: _StubTranscriptionService(),
    )));
    await settleUntil(tester,
        () => find.byKey(Key('NUI-$bundleName')).evaluate().isNotEmpty);
    await tester.tap(find.byKey(Key('NUI-$bundleName')));
    await settleUntil(
        tester, () => find.byKey(const Key('nui-play')).evaluate().isNotEmpty);

    // Never started -> play icon; tapping calls play(path).
    expect(playIcon(tester), Icons.play_arrow);
    await tester.tap(find.byKey(const Key('nui-play')));
    await settle(tester);
    expect(stub.playedPaths, hasLength(1));
    expect(stub.playedPaths.single, endsWith('/audio.wav'));
    expect(playIcon(tester), Icons.pause);

    // Playing -> tapping pauses (icon back to play); position ticked to 3 s
    // first so the next tap resolves as "resume", not "play from start".
    stub.emitPosition(const Duration(seconds: 3));
    await tester.pump();
    await tester.tap(find.byKey(const Key('nui-play')));
    await settle(tester);
    expect(stub.pauseCalls, 1);
    expect(playIcon(tester), Icons.play_arrow);

    // Paused mid-track (position > 0, not playing) -> tapping resumes, not
    // play(path) again.
    await tester.tap(find.byKey(const Key('nui-play')));
    await settle(tester);
    expect(stub.resumeCalls, 1);
    expect(stub.playedPaths, hasLength(1)); // no second play() call
    expect(playIcon(tester), Icons.pause);

    // Natural completion resets icon and slider to the start, independent
    // of the raw playingStates value (SnippetPlayer.completedEvents is the
    // authoritative signal).
    stub.emitCompleted();
    await settle(tester);
    expect(playIcon(tester), Icons.play_arrow);
    expect(
        tester.widget<Slider>(find.byKey(const Key('nui-seek'))).value,
        0);

    // Tapping play again after completion restarts from the start —
    // play(path), not resume().
    await tester.tap(find.byKey(const Key('nui-play')));
    await settle(tester);
    expect(stub.playedPaths, hasLength(2));
    expect(stub.resumeCalls, 1); // unchanged
  });

  testWidgets(
      'a late position tick after completion still restarts on play '
      '(device regression: just_audio keeps ticking ~duration in completed)',
      (tester) async {
    late String bundleName;
    await tester.runAsync(() async {
      bundleName = await seedNui(at: DateTime.utc(2100, 1, 2, 1, 0, 0));
    });

    late StubSnippetPlayer stub;
    await tester.pumpWidget(MaterialApp(
        home: NuisScreen(
      store: store,
      reader: reader,
      writer: writer,
      playerFactory: () => stub = StubSnippetPlayer(),
      transcriptionService: _StubTranscriptionService(),
    )));
    await settleUntil(tester,
        () => find.byKey(Key('NUI-$bundleName')).evaluate().isNotEmpty);
    await tester.tap(find.byKey(Key('NUI-$bundleName')));
    await settleUntil(tester,
        () => find.byKey(const Key('nui-play')).evaluate().isNotEmpty);

    stub.emitDuration(const Duration(seconds: 10));
    await tester.tap(find.byKey(const Key('nui-play')));
    await settle(tester);
    expect(stub.playedPaths, hasLength(1));

    // Natural end, then — as just_audio really does in the completed state —
    // a stray positionStream tick at ~duration arrives AFTER completedEvents.
    // The completed latch must swallow it so it can't resurrect _position and
    // reroute the next Play tap to the no-op resume().
    stub.emitCompleted();
    await settle(tester);
    stub.emitPosition(const Duration(seconds: 10));
    await tester.pump();

    expect(playIcon(tester), Icons.play_arrow);
    expect(
        tester.widget<Slider>(find.byKey(const Key('nui-seek'))).value, 0);

    await tester.tap(find.byKey(const Key('nui-play')));
    await settle(tester);
    expect(stub.playedPaths, hasLength(2)); // restarted via play(path)
    expect(stub.resumeCalls, 0); // never the no-op resume()
  });

  // A drag after a natural end is where the next
  // play starts.
  testWidgets('play after completion starts at a dragged position',
      (tester) async {
    late String bundleName;
    await tester.runAsync(() async {
      bundleName = await seedNui(at: DateTime.utc(2100, 1, 2, 1, 0, 0));
    });

    late StubSnippetPlayer stub;
    await tester.pumpWidget(MaterialApp(
        home: NuisScreen(
      store: store,
      reader: reader,
      writer: writer,
      playerFactory: () => stub = StubSnippetPlayer(),
      transcriptionService: _StubTranscriptionService(),
    )));
    await settleUntil(tester,
        () => find.byKey(Key('NUI-$bundleName')).evaluate().isNotEmpty);
    await tester.tap(find.byKey(Key('NUI-$bundleName')));
    await settleUntil(tester,
        () => find.byKey(const Key('nui-play')).evaluate().isNotEmpty);

    stub.emitDuration(const Duration(seconds: 10));
    await tester.tap(find.byKey(const Key('nui-play')));
    await settle(tester);
    stub.emitCompleted();
    await settle(tester);

    final slider = tester.widget<Slider>(find.byKey(const Key('nui-seek')));
    slider.onChangeStart!(0);
    slider.onChanged!(5000);
    slider.onChangeEnd!(5000);
    await settle(tester);
    final seeks = stub.seekPositions.length;

    await tester.tap(find.byKey(const Key('nui-play')));
    await settle(tester);
    expect(stub.playedPaths, hasLength(2));
    // playFrom, not play from 0:00.
    expect(stub.seekPositions, hasLength(seeks + 1));
    expect(stub.seekPositions.last, const Duration(milliseconds: 5000));
    expect(stub.resumeCalls, 0);
  });

  testWidgets('seek slider: enabled with the bundle length, drag value '
      'wins while dragging, onChangeEnd seeks', (tester) async {
    late String bundleName;
    await tester.runAsync(() async {
      bundleName = await seedNui(at: DateTime.utc(2100, 1, 2, 1, 0, 0));
    });

    late StubSnippetPlayer stub;
    await tester.pumpWidget(MaterialApp(
        home: NuisScreen(
      store: store,
      reader: reader,
      writer: writer,
      playerFactory: () => stub = StubSnippetPlayer(),
      transcriptionService: _StubTranscriptionService(),
    )));
    await settleUntil(tester,
        () => find.byKey(Key('NUI-$bundleName')).evaluate().isNotEmpty);
    await tester.tap(find.byKey(Key('NUI-$bundleName')));
    await settleUntil(
        tester, () => find.byKey(const Key('nui-play')).evaluate().isNotEmpty);

    // Before the player loads the file, the bundle's own length is the
    // total, so the label never reads 0:00.
    expect(
        tester.widget<Text>(find.byKey(const Key('nui-total-time'))).data,
        '0:10');

    // The bundle length is known, so the slider takes a drag before the
    // first play.
    var slider =
        tester.widget<Slider>(find.byKey(const Key('nui-seek')));
    expect(slider.max, 10000);
    expect(slider.onChanged, isNotNull);
    expect(slider.onChangeEnd, isNotNull);
    // The play icon sits on the 16 dp content margin.
    expect(tester.getTopLeft(find.byIcon(Icons.play_arrow)).dx, 16);
    expect(
        tester.widget<IconButton>(find.byKey(const Key('nui-play'))).tooltip,
        'Play the whole recording');

    stub.emitDuration(const Duration(seconds: 10));
    await tester.pump();
    slider = tester.widget<Slider>(find.byKey(const Key('nui-seek')));
    expect(slider.max, 10000);
    expect(slider.onChanged, isNotNull);

    slider.onChangeStart!(2000);
    slider.onChanged!(4000);
    await tester.pump();
    slider = tester.widget<Slider>(find.byKey(const Key('nui-seek')));
    expect(slider.value, 4000); // drag value shown while dragging

    // A stream tick landing mid-drag must not fight the user's thumb.
    stub.emitPosition(const Duration(seconds: 1));
    await tester.pump();
    slider = tester.widget<Slider>(find.byKey(const Key('nui-seek')));
    expect(slider.value, 4000);

    slider.onChangeEnd!(4000);
    await settle(tester);
    expect(stub.seekPositions, [const Duration(milliseconds: 4000)]);
    slider = tester.widget<Slider>(find.byKey(const Key('nui-seek')));
    expect(slider.value, 4000);

    // Nothing is loaded yet, so the first play loads the file at the
    // dragged position rather than resuming.
    await tester.tap(find.byKey(const Key('nui-play')));
    await settle(tester);
    expect(stub.resumeCalls, 0);
    expect(stub.playedPaths, hasLength(1));
    expect(stub.seekPositions.last, const Duration(milliseconds: 4000));
  });

  testWidgets(
      'transcription auto-runs for a provisional transcript, shows '
      'progress while pending, then replaces the transcript on success',
      (tester) async {
    late String bundleName;
    await tester.runAsync(() async {
      bundleName = await seedNui(
        at: DateTime.utc(2100, 1, 2, 1, 0, 0),
        transcriptLines: [
          TranscriptLine(DateTime.utc(2100, 1, 2, 0, 59, 45),
              DateTime.utc(2100, 1, 2, 0, 59, 55), 'hello there'),
        ],
      );
    });

    final txnStub = _StubTranscriptionService();
    await tester.pumpWidget(MaterialApp(
        home: NuisScreen(
      store: store,
      reader: reader,
      writer: writer,
      playerFactory: StubSnippetPlayer.new,
      transcriptionService: txnStub,
    )));
    await settleUntil(tester,
        () => find.byKey(Key('NUI-$bundleName')).evaluate().isNotEmpty);
    await tester.tap(find.byKey(Key('NUI-$bundleName')));
    await settleUntil(
        tester, () => find.byKey(const Key('nui-play')).evaluate().isNotEmpty);

    expect(txnStub.calls, [bundleName]); // auto-run kicked off
    // One row, no bar, no heading, no timer.
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(find.text('Quick transcript'), findsNothing);
    expect(find.textContaining('hello there'), findsOneWidget);
    expect(find.textContaining('2100-01-02T'), findsNothing,
        reason: 'no stored UTC stamp is shown');
    expect(
        tester
            .widget<Text>(find.byKey(const Key('transcript-progress-line')))
            .data,
        'Making a more accurate transcript (small, 0:00)',
        reason: 'the model and the time, always');
    // The spinner sits centred on its text.
    expect(
        tester
            .getCenter(find.byKey(const Key('transcript-progress-spinner')))
            .dy,
        moreOrLessEquals(
            tester
                .getCenter(find.byKey(const Key('transcript-progress-line')))
                .dy,
            epsilon: 0.5));
    await tester.pump(const Duration(seconds: 5));
    expect(
        tester
            .widget<Text>(find.byKey(const Key('transcript-progress-line')))
            .data,
        'Making a more accurate transcript (small, 0:05)');

    txnStub.completers.single.complete('[0:00–0:05] hello audio transcript');
    await settle(tester);

    expect(find.byKey(const Key('transcript-progress-line')), findsNothing);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.text('0:00  hello audio transcript'), findsOneWidget);
  });

  // A bare "Transcribing recording" line
  // with a moving bar cannot tell a long decode from a hang.
  testWidgets(
      'the progress line names the review model and an elapsed time that '
      'advances every second', (tester) async {
    late String bundleName;
    await tester.runAsync(() async {
      bundleName = await seedNui(
        at: DateTime.utc(2100, 1, 2, 1, 0, 0),
        transcriptLines: [
          TranscriptLine(DateTime.utc(2100, 1, 2, 0, 59, 45),
              DateTime.utc(2100, 1, 2, 0, 59, 55), 'hello there'),
        ],
      );
    });

    final txnStub = _StubTranscriptionService();
    await tester.pumpWidget(MaterialApp(
        home: NuisScreen(
      store: store,
      reader: reader,
      writer: writer,
      playerFactory: StubSnippetPlayer.new,
      transcriptionService: txnStub,
    )));
    await settleUntil(tester,
        () => find.byKey(Key('NUI-$bundleName')).evaluate().isNotEmpty);
    await tester.tap(find.byKey(Key('NUI-$bundleName')));
    await settleUntil(
        tester, () => find.byKey(const Key('nui-play')).evaluate().isNotEmpty);

    // No settings file and no path_provider channel in a widget test, so the
    // screen falls back to the review default, which is the model the
    // service itself would use.
    expect(
        tester
            .widget<Text>(find.byKey(const Key('transcript-progress-line')))
            .data,
        startsWith('Making a more accurate transcript (small, '));

    final before = _progressElapsedSeconds(tester);
    await tester.pump(const Duration(seconds: 7));
    expect(_progressElapsedSeconds(tester), before + 7);
    await tester.pump(const Duration(seconds: 40));
    expect(_progressElapsedSeconds(tester), before + 47,
        reason: 'the line keeps counting until the wait bound');

    txnStub.completers.single.complete('[0:00–0:05] hello audio transcript');
    await settle(tester);
    expect(find.byKey(const Key('transcript-progress-line')), findsNothing);
  });

  testWidgets(
      'cached full transcript renders immediately, no transcription run',
      (tester) async {
    late String bundleName;
    await tester.runAsync(() async {
      bundleName = await seedNui(at: DateTime.utc(2100, 1, 2, 1, 0, 0));
      await File('${tmp.path}/incidents/$bundleName/transcript.txt')
          .writeAsString(
        '# transcribed from audio: tiny-q5_1 2100-01-02T06:35:00.000Z\n'
        '[0:00–0:05] Full text here\n',
      );
    });

    final txnStub = _StubTranscriptionService();
    await tester.pumpWidget(MaterialApp(
        home: NuisScreen(
      store: store,
      reader: reader,
      writer: writer,
      playerFactory: StubSnippetPlayer.new,
      transcriptionService: txnStub,
    )));
    await settleUntil(tester,
        () => find.byKey(Key('NUI-$bundleName')).evaluate().isNotEmpty);
    await tester.tap(find.byKey(Key('NUI-$bundleName')));
    await settleUntil(
        tester, () => find.byKey(const Key('nui-play')).evaluate().isNotEmpty);

    expect(txnStub.calls, isEmpty); // not auto-run — already full
    expect(find.text('0:00  Full text here'), findsOneWidget);
  });

  testWidgets(
      'transcription failure shows retry keeping provisional text; retry '
      'can succeed', (tester) async {
    late String bundleName;
    await tester.runAsync(() async {
      bundleName = await seedNui(
        at: DateTime.utc(2100, 1, 2, 1, 0, 0),
        transcriptLines: [
          TranscriptLine(DateTime.utc(2100, 1, 2, 0, 59, 45),
              DateTime.utc(2100, 1, 2, 0, 59, 55), 'hello there'),
        ],
      );
    });

    final txnStub = _StubTranscriptionService();
    await tester.pumpWidget(MaterialApp(
        home: NuisScreen(
      store: store,
      reader: reader,
      writer: writer,
      playerFactory: StubSnippetPlayer.new,
      transcriptionService: txnStub,
    )));
    await settleUntil(tester,
        () => find.byKey(Key('NUI-$bundleName')).evaluate().isNotEmpty);
    await tester.tap(find.byKey(Key('NUI-$bundleName')));
    await settleUntil(
        tester, () => find.byKey(const Key('nui-play')).evaluate().isNotEmpty);

    expect(txnStub.calls, [bundleName]);
    txnStub.completers.single
        .completeError(NuiTranscriptionException('decode failed'));
    await settle(tester);

    expect(
        find.text('This is the quick transcript made while recording. It '
            'may contain mistakes. A more accurate one could not be made '
            'right now.'),
        findsOneWidget);
    expect(find.text('Try again'), findsOneWidget);
    expect(find.textContaining('decode failed'), findsNothing);
    expect(find.textContaining('hello there'), findsOneWidget); // kept
    expect(find.byKey(const Key('transcript-retry')), findsOneWidget);

    await tester.tap(find.byKey(const Key('transcript-retry')));
    await settle(tester);
    expect(txnStub.calls, [bundleName, bundleName]);
    expect(find.byKey(const Key('transcript-progress-line')), findsOneWidget);

    txnStub.completers.last.complete('[0:00–0:05] transcribed now');
    // The row shows at least 1 s after Try again.
    await tester.pump(const Duration(seconds: 1));
    await settle(tester);
    expect(find.byKey(const Key('transcript-error')), findsNothing);
    expect(find.text('0:00  transcribed now'), findsOneWidget);
  });

  // Loading is said, not a bare spinner.
  testWidgets('the review says Loading until the bundle is read',
      (tester) async {
    late String bundleName;
    await tester.runAsync(() async {
      bundleName = await seedNui(at: DateTime.utc(2100, 1, 2, 1, 0, 0));
    });
    await tester.pumpWidget(MaterialApp(
        home: NuiDetailScreen(
      bundleName: bundleName,
      store: store,
      reader: reader,
      writer: writer,
      playerFactory: StubSnippetPlayer.new,
      transcriptionService: _StubTranscriptionService(),
      nuiReviewTranscription: false,
    )));
    expect(find.text('Loading…'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    await settleUntil(
        tester, () => find.byKey(const Key('nui-play')).evaluate().isNotEmpty);
    expect(find.text('Loading…'), findsNothing);
  });

  // A retry that fails too is no dead end;
  // It is seen to run and says it failed again.
  testWidgets('a failed retry shows its progress, says so and offers a retry '
      'again',
      (tester) async {
    late String bundleName;
    await tester.runAsync(() async {
      bundleName = await seedNui(
        at: DateTime.utc(2100, 1, 2, 1, 0, 0),
        transcriptLines: [
          TranscriptLine(DateTime.utc(2100, 1, 2, 0, 59, 45),
              DateTime.utc(2100, 1, 2, 0, 59, 55), 'hello there'),
        ],
      );
    });
    final txnStub = _StubTranscriptionService();
    await tester.pumpWidget(MaterialApp(
        home: NuiDetailScreen(
      bundleName: bundleName,
      store: store,
      reader: reader,
      writer: writer,
      playerFactory: StubSnippetPlayer.new,
      transcriptionService: txnStub,
    )));
    await settleUntil(
        tester, () => find.byKey(const Key('nui-play')).evaluate().isNotEmpty);
    txnStub.completers.single
        .completeError(NuiTranscriptionException('decode failed'));
    await settle(tester);
    // The first failure, in the normal text colour, the button under it.
    final error = find.byKey(const Key('transcript-error'));
    final first = tester.widget<Text>(error);
    expect(first.style?.color,
        Theme.of(tester.element(find.byType(NuiDetailScreen)))
            .textTheme
            .bodyMedium
            ?.color);
    expect(
        tester.getTopLeft(find.byKey(const Key('transcript-retry'))).dy,
        greaterThanOrEqualTo(tester.getBottomLeft(error).dy));
    await tester.tap(find.byKey(const Key('transcript-retry')));
    await settle(tester);
    txnStub.completers.last
        .completeError(NuiTranscriptionException('decode failed'));
    await settle(tester);
    // A fast failure still shows the progress row for 1 s.
    expect(find.byKey(const Key('transcript-progress-line')), findsOneWidget);
    expect(find.byKey(const Key('transcript-error')), findsNothing);
    await tester.pump(const Duration(seconds: 1));
    await settle(tester);

    // A failed retry ends the retry for this visit.
    expect(
        find.text('The more accurate transcript still could not be made. '
            'The quick one below is kept. Open this NUI again later to try '
            'again.'),
        findsOneWidget);
    expect(find.byKey(const Key('transcript-progress-line')), findsNothing);
    expect(find.byKey(const Key('transcript-retry')), findsNothing);
    expect(find.textContaining('hello there'), findsOneWidget);
    expect(txnStub.completers, hasLength(2));
  });

  // No words never blank the quick lines.
  testWidgets(
      'a review with no words keeps the quick transcript and shows the '
      'failure row, also after reopening', (tester) async {
    late String bundleName;
    await tester.runAsync(() async {
      bundleName = await seedNui(
        at: DateTime.utc(2100, 1, 2, 1, 0, 0),
        transcriptLines: [
          TranscriptLine(DateTime.utc(2100, 1, 2, 0, 59, 45),
              DateTime.utc(2100, 1, 2, 0, 59, 55), 'hello there'),
        ],
      );
    });

    final txnStub = _StubTranscriptionService();
    await tester.pumpWidget(MaterialApp(
        home: NuisScreen(
      store: store,
      reader: reader,
      writer: writer,
      playerFactory: StubSnippetPlayer.new,
      transcriptionService: txnStub,
    )));
    await settleUntil(tester,
        () => find.byKey(Key('NUI-$bundleName')).evaluate().isNotEmpty);
    await tester.tap(find.byKey(Key('NUI-$bundleName')));
    await settleUntil(
        tester, () => find.byKey(const Key('nui-play')).evaluate().isNotEmpty);

    txnStub.completers.single.complete('');
    await settle(tester);
    expect(find.textContaining('hello there'), findsOneWidget);
    expect(find.byKey(const Key('nui-transcript-empty')), findsNothing);
    expect(find.byKey(const Key('transcript-error')), findsOneWidget);
    expect(find.byKey(const Key('transcript-progress-line')), findsNothing);

    Navigator.of(tester.element(find.byKey(const Key('nui-play')))).pop();
    await settleUntil(
        tester, () => find.byKey(const Key('nui-play')).evaluate().isEmpty);
    await tester.tap(find.byKey(Key('NUI-$bundleName')));
    await settleUntil(
        tester, () => find.byKey(const Key('nui-play')).evaluate().isNotEmpty);
    expect(find.textContaining('hello there'), findsOneWidget);
    expect(txnStub.calls, [bundleName, bundleName]);
    txnStub.completers.last.complete('');
    await settle(tester);
    expect(find.textContaining('hello there'), findsOneWidget);
  });

  testWidgets('no words in either transcript reads "No words were recognized."',
      (tester) async {
    late String bundleName;
    await tester.runAsync(() async {
      bundleName = await seedNui(at: DateTime.utc(2100, 1, 2, 1, 0, 0));
    });

    final txnStub = _StubTranscriptionService();
    await tester.pumpWidget(MaterialApp(
        home: NuisScreen(
      store: store,
      reader: reader,
      writer: writer,
      playerFactory: StubSnippetPlayer.new,
      transcriptionService: txnStub,
    )));
    await settleUntil(tester,
        () => find.byKey(Key('NUI-$bundleName')).evaluate().isNotEmpty);
    await tester.tap(find.byKey(Key('NUI-$bundleName')));
    await settleUntil(
        tester, () => find.byKey(const Key('nui-play')).evaluate().isNotEmpty);

    txnStub.completers.single.complete('');
    await settle(tester);
    expect(find.text('No words were recognized.'), findsOneWidget);
    expect(find.byKey(const Key('transcript-error')), findsNothing);
  });

  // The screen stops waiting after its
  // bound, and a late result still lands.
  test('the review wait is four times the audio, at least 60 s', () {
    expect(reviewWaitBound(null), const Duration(seconds: 60));
    expect(reviewWaitBound(const Duration(seconds: 10)),
        const Duration(seconds: 60));
    expect(reviewWaitBound(const Duration(seconds: 30)),
        const Duration(seconds: 120));
  });

  testWidgets('a review run past its bound says it is still coming, and a '
      'late result still replaces the text', (tester) async {
    late String bundleName;
    await tester.runAsync(() async {
      bundleName = await seedNui(
        at: DateTime.utc(2100, 1, 2, 1, 0, 0),
        transcriptLines: [
          TranscriptLine(DateTime.utc(2100, 1, 2, 0, 59, 45),
              DateTime.utc(2100, 1, 2, 0, 59, 55), 'hello there'),
        ],
      );
    });

    final txnStub = _StubTranscriptionService();
    await tester.pumpWidget(MaterialApp(
        home: NuisScreen(
      store: store,
      reader: reader,
      writer: writer,
      playerFactory: StubSnippetPlayer.new,
      transcriptionService: txnStub,
    )));
    await settleUntil(tester,
        () => find.byKey(Key('NUI-$bundleName')).evaluate().isNotEmpty);
    await tester.tap(find.byKey(Key('NUI-$bundleName')));
    await settleUntil(
        tester, () => find.byKey(const Key('nui-play')).evaluate().isNotEmpty);
    expect(find.byKey(const Key('transcript-progress-line')), findsOneWidget);

    await tester.pump(const Duration(seconds: 61));
    expect(find.byKey(const Key('transcript-progress-line')), findsNothing);
    // Waiting, not failure, and no button.
    expect(
        find.text('The more accurate transcript is still being made. It '
            'replaces the text below when it is ready. You can leave this '
            'page.'),
        findsOneWidget);
    expect(find.byKey(const Key('transcript-retry')), findsNothing);
    expect(find.textContaining('hello there'), findsOneWidget);

    txnStub.completers.single.complete('[0:00–0:05] late but here');
    await settle(tester);
    expect(find.byKey(const Key('transcript-error')), findsNothing);
    expect(find.text('0:00  late but here'), findsOneWidget);
  });

  testWidgets(
      'delete confirm removes the bundle dir, nulls the store ref, and '
      'refreshes the list', (tester) async {
    late String bundleName;
    await tester.runAsync(() async {
      bundleName = await seedNui(at: DateTime.utc(2100, 1, 2, 1, 0, 0));
      await store.addEvent(AnalysisEvent(
        tsMillis: 1000,
        difficulty: true,
        freqSummaryDb: List<double>.filled(8, 20),
        nuiRef: bundleName,
      ));
    });

    await tester.pumpWidget(MaterialApp(
        home: NuisScreen(
      store: store,
      reader: reader,
      writer: writer,
      // No platform channel is registered for just_audio in the
      // widget-test harness — go through the stub so the detail screen's
      // player init/dispose doesn't touch a real AudioPlayer.
      playerFactory: StubSnippetPlayer.new,
      transcriptionService: _StubTranscriptionService(),
    )));
    await settleUntil(tester,
        () => find.byKey(Key('NUI-$bundleName')).evaluate().isNotEmpty);

    await tester.tap(find.byKey(Key('NUI-$bundleName')));
    await settleUntil(
        tester, () => find.byKey(const Key('nui-delete')).evaluate().isNotEmpty);

    // An app-bar icon, always in view.
    expect(
        find.descendant(
            of: find.byType(AppBar),
            matching: find.byKey(const Key('nui-delete'))),
        findsOneWidget);
    await tester.tap(find.byKey(const Key('nui-delete')));
    await settle(tester);
    expect(find.text('Delete this NUI?'), findsOneWidget);
    // Says it is final and what stays counted.
    expect(
        find.text('Its recording and transcript are deleted from this '
            'phone. This cannot be undone. Insights still counts it.'),
        findsOneWidget);
    final confirm = tester
        .widget<FilledButton>(find.byKey(const Key('nui-delete-confirm')));
    expect(
        confirm.style!.backgroundColor!.resolve({}),
        Theme.of(tester.element(find.byKey(const Key('nui-delete-confirm'))))
            .colorScheme
            .error);
    await tester.tap(find.byKey(const Key('nui-delete-confirm')));
    await settleUntil(tester,
        () => find.byKey(const Key('nuis-empty')).evaluate().isNotEmpty);

    expect(Directory('${tmp.path}/incidents/$bundleName').existsSync(),
        isFalse);
    final events = await tester.runAsync(store.events);
    expect(events!.single.nuiRef, isNull);
  });

  group('Transcribe with Turbo',
      () {
    Future<_StubTranscriptionService> openDetail(
      WidgetTester tester, {
      String? fullTranscript,
      bool staged = true,
    }) async {
      late String bundleName;
      await tester.runAsync(() async {
        bundleName = await seedNui(
          at: DateTime.utc(2100, 1, 2, 1, 0, 0),
          fullTranscript: fullTranscript,
          transcriptLines: [
            TranscriptLine(DateTime.utc(2100, 1, 2, 0, 59, 45),
                DateTime.utc(2100, 1, 2, 0, 59, 55), 'hello there'),
          ],
        );
      });
      final service = _StubTranscriptionService()..turboStaged = staged;
      await tester.pumpWidget(MaterialApp(
          home: NuiDetailScreen(
        bundleName: bundleName,
        store: store,
        reader: reader,
        writer: writer,
        playerFactory: StubSnippetPlayer.new,
        transcriptionService: service,
      )));
      await settleUntil(tester,
          () => find.byKey(const Key('nui-play')).evaluate().isNotEmpty);
      return service;
    }

    testWidgets('is offered next to a transcript from another model',
        (tester) async {
      await openDetail(tester, fullTranscript: '[0:00–0:02] small words\n');
      expect(find.byKey(const Key('turbo-transcribe')), findsOneWidget);
      expect(find.text('Transcribe with Turbo'), findsOneWidget);
    });

    testWidgets('is offered over a provisional transcript', (tester) async {
      await openDetail(tester);
      expect(find.byKey(const Key('turbo-transcribe')), findsOneWidget);
    });

    testWidgets('is hidden when the shown transcript came from Turbo',
        (tester) async {
      late String bundleName;
      await tester.runAsync(() async {
        bundleName = await seedNui(at: DateTime.utc(2100, 1, 2, 1, 0, 0));
        await File('${tmp.path}/incidents/$bundleName/transcript.txt')
            .writeAsString(
                '# transcribed from audio: large-v3-turbo-q5_0 2100-01-02T01:00:00.000Z\n'
                '[0:00–0:02] turbo words\n');
      });
      await tester.pumpWidget(MaterialApp(
          home: NuiDetailScreen(
        bundleName: bundleName,
        store: store,
        reader: reader,
        writer: writer,
        playerFactory: StubSnippetPlayer.new,
        transcriptionService: _StubTranscriptionService(),
      )));
      await settleUntil(tester,
          () => find.byKey(const Key('nui-play')).evaluate().isNotEmpty);
      expect(find.byKey(const Key('turbo-transcribe')), findsNothing);
    });

    testWidgets('runs when the model is present, adds its own section, hides',
        (tester) async {
      final service = await openDetail(tester,
          fullTranscript: '[0:00–0:02] small words\n');
      await tester.tap(find.byKey(const Key('turbo-transcribe')));
      await settleUntil(tester,
          () => find.textContaining('turbo words').evaluate().isNotEmpty);
      expect(find.byKey(const Key('turbo-download-dialog')), findsNothing);
      expect(service.turboCalls, hasLength(1));
      expect(find.byKey(const Key('turbo-transcribe')), findsNothing);
      // The small transcript is kept beside the Turbo one.
      expect(find.textContaining('small words'), findsOneWidget);
      expect(find.byKey(const Key('nui-turbo-heading')), findsOneWidget);
    });

    testWidgets('a Turbo file is its own section with model and time',
        (tester) async {
      late String bundleName;
      await tester.runAsync(() async {
        bundleName = await seedNui(
            at: DateTime.utc(2100, 1, 2, 1, 0, 0),
            fullTranscript: '[0:00–0:02] small words\n');
        final dir = '${tmp.path}/incidents/$bundleName';
        await File('$dir/transcript.txt').writeAsString(
            '# transcribed from audio: small-q5_1 x decode_ms=37200\n'
            '[0:00–0:02] small words\n');
        await File('$dir/transcript_turbo.txt').writeAsString(
            '# transcribed from audio: large-v3-turbo-q5_0 x decode_ms=286500\n'
            '[0:00–0:02] turbo words\n');
      });
      await tester.pumpWidget(MaterialApp(
          home: NuiDetailScreen(
        bundleName: bundleName,
        store: store,
        reader: reader,
        writer: writer,
        playerFactory: StubSnippetPlayer.new,
        transcriptionService: _StubTranscriptionService(),
      )));
      await settleUntil(tester,
          () => find.byKey(const Key('nui-play')).evaluate().isNotEmpty);
      expect(find.text('small (37.2 s)'), findsOneWidget);
      expect(find.text('Turbo, large-v3-turbo (286.5 s)'), findsOneWidget);
      expect(find.textContaining('small words'), findsOneWidget);
      expect(find.textContaining('turbo words'), findsOneWidget);
      expect(find.byKey(const Key('turbo-transcribe')), findsNothing);
    });

    testWidgets('a legacy transcript.txt holding Turbo shows once, as Turbo',
        (tester) async {
      late String bundleName;
      await tester.runAsync(() async {
        bundleName = await seedNui(at: DateTime.utc(2100, 1, 2, 1, 0, 0));
        await File('${tmp.path}/incidents/$bundleName/transcript.txt')
            .writeAsString(
                '# transcribed from audio: large-v3-turbo-q5_0 x\n'
                '[0:00–0:02] turbo words\n');
      });
      await tester.pumpWidget(MaterialApp(
          home: NuiDetailScreen(
        bundleName: bundleName,
        store: store,
        reader: reader,
        writer: writer,
        playerFactory: StubSnippetPlayer.new,
        transcriptionService: _StubTranscriptionService(),
      )));
      await settleUntil(tester,
          () => find.byKey(const Key('nui-play')).evaluate().isNotEmpty);
      expect(find.text('Turbo, large-v3-turbo'), findsOneWidget);
      expect(find.textContaining('turbo words'), findsOneWidget);
      expect(find.byKey(const Key('nui-transcript-heading')), findsNothing);
    });

    testWidgets('asks before downloading and cancel changes nothing',
        (tester) async {
      final service = await openDetail(tester,
          fullTranscript: '[0:00–0:02] small words\n', staged: false);
      await tester.tap(find.byKey(const Key('turbo-transcribe')));
      await settle(tester);
      expect(find.text('Download Turbo model (574 MB)?'), findsOneWidget);
      await tester.tap(find.byKey(const Key('turbo-download-cancel')));
      await settle(tester);
      expect(service.turboCalls, isEmpty);
      expect(find.textContaining('small words'), findsOneWidget);
      expect(find.byKey(const Key('turbo-transcribe')), findsOneWidget);
    });

    testWidgets('confirming the download starts the run', (tester) async {
      final service = await openDetail(tester,
          fullTranscript: '[0:00–0:02] small words\n', staged: false);
      await tester.tap(find.byKey(const Key('turbo-transcribe')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('turbo-download-confirm')));
      await settleUntil(tester,
          () => find.textContaining('turbo words').evaluate().isNotEmpty);
      expect(service.turboCalls, hasLength(1));
    });

    testWidgets('a failure shows a short message and keeps the text',
        (tester) async {
      final service = await openDetail(tester,
          fullTranscript: '[0:00–0:02] small words\n');
      service.turboFailure = NuiTranscriptionException('boom');
      await tester.tap(find.byKey(const Key('turbo-transcribe')));
      await settleUntil(tester,
          () => find.byKey(const Key('turbo-error')).evaluate().isNotEmpty);
      expect(find.text('Turbo transcription failed. Try again.'),
          findsOneWidget);
      expect(find.textContaining('small words'), findsOneWidget);
      expect(find.byKey(const Key('turbo-transcribe')), findsOneWidget);
    });
  });

  group('marked window', () {
    // The seeded span covers 10 s ending at `at`, so an offset of N seconds
    // into the bundle's audio is `at − (10 − N) s`.
    final at = DateTime.utc(2100, 1, 2, 1, 0, 0);

    /// Three full-transcript lines spanning the 10 s recording. With a marked
    /// window of 0:06–0:10, the first sits entirely before it and the other
    /// two overlap it.
    const transcript = '[0:00–0:03] before the window\n'
        '[0:04–0:07] straddles the window edge\n'
        '[0:07–0:10] inside the window\n';

    /// The transcript lines rendered with a marker background — i.e. the ones
    /// the operator sees called out.
    List<String> markedLines(WidgetTester tester) {
      final widget = tester.widget<SelectableText>(
          find.byKey(const Key('nui-transcript')));
      final children = widget.textSpan!.children!.cast<TextSpan>();
      return [
        for (final span in children)
          if (span.style?.backgroundColor != null) span.text!.trim(),
      ];
    }

    Future<StubSnippetPlayer> openDetail(
      WidgetTester tester,
      String bundleName, {
      Duration? duration = const Duration(seconds: 10),
    }) async {
      late StubSnippetPlayer stub;
      await tester.pumpWidget(MaterialApp(
          home: NuisScreen(
        store: store,
        reader: reader,
        writer: writer,
        playerFactory: () => stub = StubSnippetPlayer(),
        transcriptionService: _StubTranscriptionService(),
      )));
      await settleUntil(tester,
          () => find.byKey(Key('NUI-$bundleName')).evaluate().isNotEmpty);
      await tester.tap(find.byKey(Key('NUI-$bundleName')));
      await settleUntil(tester,
          () => find.byKey(const Key('nui-play')).evaluate().isNotEmpty);
      if (duration != null) {
        // The player's own total, as after the first play.
        stub.emitDuration(duration);
        await settle(tester);
      }
      return stub;
    }

    testWidgets(
        'transcript spans carry no inherited-style overrides — the marker '
        'must not drag the body into Flutter\'s fallback text style',
        (tester) async {
      // Device regression: building the spans off
      // `DefaultTextStyle.of(context)` rendered the entire transcript at
      // 48 px red with a double yellow underline, because this subtree has
      // no DefaultTextStyle ancestor and `of` falls back. Every span must
      // either carry no style (unmarked) or ONLY the marker's own overrides
      // (marked) — never a size, never a decoration.
      late String bundleName;
      await tester.runAsync(() async {
        bundleName = await seedNui(
          at: at,
          markedStart: at.subtract(const Duration(seconds: 4)),
          markedEnd: at,
          fullTranscript: transcript,
        );
      });

      await openDetail(tester, bundleName);

      final widget = tester.widget<SelectableText>(
          find.byKey(const Key('nui-transcript')));
      expect(widget.style, isNull, reason: 'body style comes from the theme');
      for (final span in widget.textSpan!.children!.cast<TextSpan>()) {
        expect(span.style?.fontSize, isNull, reason: span.text);
        expect(span.style?.decoration, isNull, reason: span.text);
        // A marked span may only add background/colour/weight.
        expect(span.style?.inherit ?? true, isTrue, reason: span.text);
      }
    });

    testWidgets(
        'an auto-detected span is captioned without a band and marks the '
        'overlapping transcript lines', (tester) async {
      late String bundleName;
      await tester.runAsync(() async {
        bundleName = await seedNui(
          at: at,
          markedStart: at.subtract(const Duration(seconds: 4)),
          markedEnd: at,
          fullTranscript: transcript,
        );
      });

      await openDetail(tester, bundleName);

      expect(
          tester
              .widget<Text>(find.byKey(const Key('nui-marker-caption')))
              .data,
          'You had trouble following here (highlighted below). Play this '
          'moment starts 5 seconds earlier, so you hear what was said just '
          'before.');
      expect(find.byKey(const Key('nui-marker-band')), findsNothing);
      // Only the two lines overlapping 0:06–0:10 are called out; the line
      // that ends at 0:03 is left plain.
      expect(markedLines(tester), [
        '0:04  straddles the window edge',
        '0:07  inside the window',
      ]);
    });

    testWidgets('a manual flag is captioned as a point, not a span',
        (tester) async {
      late String bundleName;
      await tester.runAsync(() async {
        bundleName = await seedNui(
          at: at,
          trigger: NuiTrigger.manualflag,
          markedStart: at,
          markedEnd: at,
          fullTranscript: transcript,
        );
      });

      final stub = await openDetail(tester, bundleName);

      expect(
          tester
              .widget<Text>(find.byKey(const Key('nui-marker-caption')))
              .data,
          'You flagged this moment. The recording ends where you tapped '
          'Flag NUI.');
      // Playing from the end plays nothing, so there is no control for it;
      // the seconds before it are offered, only for a recording longer
      // than 10 s.
      expect(find.byKey(const Key('nui-marker-seek')), findsNothing);
      expect(find.text('Play the last 10 seconds'), findsNothing,
          reason: 'the bundle holds 10 s');
      stub.emitDuration(const Duration(seconds: 11));
      await settle(tester);
      expect(find.text('Play the last 10 seconds'), findsOneWidget);
    });

    testWidgets('play the last 10 seconds starts 10 s before the end',
        (tester) async {
      late String bundleName;
      await tester.runAsync(() async {
        bundleName = await seedNui(
          at: at,
          trigger: NuiTrigger.manualflag,
          markedStart: at,
          markedEnd: at,
          fullTranscript: transcript,
        );
      });

      final stub = await openDetail(tester, bundleName);
      stub.emitDuration(const Duration(seconds: 40));
      await settle(tester);
      await tester.tap(find.byKey(const Key('nui-play-last')));
      await settle(tester);

      expect(stub.seekPositions, [const Duration(seconds: 30)]);
      expect(stub.playedPaths, hasLength(1));
      expect(find.byIcon(Icons.pause), findsOneWidget);
      // One label while it plays; the player's pause stops it.
      expect(find.text('Play the last 10 seconds'), findsOneWidget);
      expect(find.text('Stop'), findsNothing);
      await tester.tap(find.byKey(const Key('nui-play')));
      await settle(tester);
      expect(stub.pauseCalls, 1);
    });

    testWidgets('a flag inside the recording names its point and plays it',
        (tester) async {
      late String bundleName;
      await tester.runAsync(() async {
        bundleName = await seedNui(
          at: at,
          trigger: NuiTrigger.manualflag,
          markedStart: at.subtract(const Duration(seconds: 6)),
          markedEnd: at.subtract(const Duration(seconds: 6)),
          fullTranscript: transcript,
        );
      });

      final stub = await openDetail(tester, bundleName);

      expect(
          tester
              .widget<Text>(find.byKey(const Key('nui-marker-caption')))
              .data,
          'You flagged this recording at 0:04.');
      await tester.tap(find.byKey(const Key('nui-marker-seek')));
      await settle(tester);
      expect(stub.seekPositions, [const Duration(seconds: 4)]);
    });

    testWidgets(
        'a bundle without a marked window says so instead of showing nothing',
        (tester) async {
      late String bundleName;
      await tester.runAsync(() async {
        // No markedStart/markedEnd — exactly a pre-v2 bundle.
        bundleName = await seedNui(at: at, fullTranscript: transcript);
      });

      await openDetail(tester, bundleName);

      expect(
          tester
              .widget<Text>(find.byKey(const Key('nui-marker-caption')))
              .data,
          'The exact moment was not saved for this NUI.');
      expect(find.byKey(const Key('nui-marker-band')), findsNothing);
      expect(find.byKey(const Key('nui-marker-seek')), findsNothing);
      // Nothing is guessed at: every line renders plain.
      expect(markedLines(tester), isEmpty);
    });

    testWidgets('play this moment plays from 5 s before the window start',
        (tester) async {
      late String bundleName;
      await tester.runAsync(() async {
        bundleName = await seedNui(
          at: at,
          markedStart: at.subtract(const Duration(seconds: 4)),
          markedEnd: at,
          fullTranscript: transcript,
        );
      });

      final stub = await openDetail(tester, bundleName);
      expect(find.text('Play this moment'), findsOneWidget);
      // On its own row under the caption, at the page margin.
      final caption =
          tester.getRect(find.byKey(const Key('nui-marker-caption')));
      final button = tester.getRect(find.byKey(const Key('nui-marker-seek')));
      expect(button.top, greaterThanOrEqualTo(caption.bottom));
      expect(button.left, caption.left);
      await tester.tap(find.byKey(const Key('nui-marker-seek')));
      await settle(tester);

      // The window starts at 0:06, the lead-in at 0:01.
      expect(stub.seekPositions, [const Duration(seconds: 1)]);
      expect(stub.playedPaths, hasLength(1));
      expect(
          tester.widget<Slider>(find.byKey(const Key('nui-seek'))).value,
          1000);
      // The one player shows it: pause on the player, the moment control
      // keeps its label and icon.
      expect(find.byIcon(Icons.pause), findsOneWidget);
      expect(find.text('Play this moment'), findsOneWidget);
      expect(find.byIcon(Icons.play_circle_outline), findsOneWidget);
      expect(find.text('Stop'), findsNothing);
      stub.emitPosition(const Duration(seconds: 2));
      await settle(tester);
      expect(
          tester.widget<Slider>(find.byKey(const Key('nui-seek'))).value,
          2000);
      await tester.tap(find.byKey(const Key('nui-play')));
      await settle(tester);
      expect(stub.pauseCalls, 1);
    });

    testWidgets('a window near the start offers no second play control',
        (tester) async {
      late String bundleName;
      await tester.runAsync(() async {
        // The 10 s audio ends at `at`; the window starts at 0:03.
        bundleName = await seedNui(
          at: at,
          markedStart: at.subtract(const Duration(seconds: 7)),
          markedEnd: at,
          fullTranscript: transcript,
        );
      });

      // It would play from 0:00 like the player's play, so neither the
      // control nor its sentence shows.
      await openDetail(tester, bundleName);
      expect(
          tester
              .widget<Text>(find.byKey(const Key('nui-marker-caption')))
              .data,
          'You had trouble following here (highlighted below).');
      expect(find.byKey(const Key('nui-marker-seek')), findsNothing);
    });

    testWidgets('a window at 0:00 offers no second play control',
        (tester) async {
      late String bundleName;
      await tester.runAsync(() async {
        // The 10 s audio ends at `at`; the window starts at 0:00.
        bundleName = await seedNui(
          at: at,
          markedStart: at.subtract(const Duration(seconds: 10)),
          markedEnd: at,
          fullTranscript: transcript,
        );
      });

      await openDetail(tester, bundleName);
      expect(
          tester
              .widget<Text>(find.byKey(const Key('nui-marker-caption')))
              .data,
          'You had trouble following here (highlighted below).');
      expect(find.byKey(const Key('nui-marker-seek')), findsNothing);
    });

    test('the audio format reads in plain words', () {
      expect(audioFormatLabel('aac-64k-mono'), 'AAC 64 kbit/s mono');
      expect(audioFormatLabel('pcm16-wav'), 'WAV 16-bit');
      expect(audioFormatLabel('opus'), 'opus');
      expect(audioFormatLabel(null), '-');
    });

    test('the moment caption names the control only when it shows', () {
      expect(momentCaption(playable: false),
          'You had trouble following here (highlighted below).');
      expect(momentCaption(playable: true),
          'You had trouble following here (highlighted below). Play this '
          'moment starts 5 seconds earlier, so you hear what was said just '
          'before.');
      expect(momentCaption(playable: false, unmarkedAt: '0:03'),
          'You had trouble following at 0:03.');
    });

    testWidgets('the seek slider is named and read in m:ss', (tester) async {
      final handle = tester.ensureSemantics();
      late String bundleName;
      await tester.runAsync(() async {
        bundleName = await seedNui(
          at: at,
          markedStart: at.subtract(const Duration(seconds: 4)),
          markedEnd: at,
          fullTranscript: transcript,
        );
      });
      await openDetail(tester, bundleName);
      final data = tester
          .getSemantics(find.byKey(const Key('nui-seek')))
          .getSemanticsData();
      expect(data.label, 'Playback position');
      expect(data.value, '0:00 of 0:10');
      handle.dispose();
    });

    testWidgets('playing the moment after natural end starts at the marker',
        (tester) async {
      // Regression guard for the completed-latch interaction: without
      // clearing it, the position would be swallowed and the slider would
      // stay at zero.
      late String bundleName;
      await tester.runAsync(() async {
        bundleName = await seedNui(
          at: at,
          markedStart: at.subtract(const Duration(seconds: 4)),
          markedEnd: at,
          fullTranscript: transcript,
        );
      });

      final stub = await openDetail(tester, bundleName);
      stub.emitCompleted();
      await settle(tester);

      await tester.tap(find.byKey(const Key('nui-marker-seek')));
      await settle(tester);

      expect(
          tester.widget<Slider>(find.byKey(const Key('nui-seek'))).value,
          1000);
      expect(stub.playedPaths, hasLength(1));
      expect(find.byIcon(Icons.pause), findsOneWidget);
    });

    testWidgets('a stamp equal to the line before is left blank',
        (tester) async {
      late String bundleName;
      await tester.runAsync(() async {
        bundleName = await seedNui(
          at: at,
          markedStart: at.subtract(const Duration(seconds: 4)),
          markedEnd: at,
          fullTranscript: '[0:01–0:02] Hä?\n[0:01–0:03] Was?\n'
              '[0:04–0:05] Ach so.\n',
        );
      });

      await openDetail(tester, bundleName);

      final body = tester
          .widget<SelectableText>(find.byKey(const Key('nui-transcript')))
          .textSpan!
          .toPlainText();
      expect(body,
          '0:01  Hä?\n${blankStamp('0:01')}  Was?\n0:04  Ach so.');
      expect(blankStamp('0:01'), '\u2007\u2008\u2007\u2007');
    });

    testWidgets('a provisional transcript reads in offsets from the audio '
        'start', (tester) async {
      late String bundleName;
      await tester.runAsync(() async {
        // The audio covers the 10 s before `at`; the marked window ends at
        // `at`, which anchors the offsets.
        bundleName = await seedNui(
          at: at,
          markedStart: at.subtract(const Duration(seconds: 4)),
          markedEnd: at,
          transcriptLines: [
            TranscriptLine(at.subtract(const Duration(seconds: 12)),
                at.subtract(const Duration(seconds: 9)), 'before the audio'),
            TranscriptLine(at.subtract(const Duration(seconds: 9)),
                at.subtract(const Duration(seconds: 5)), 'Was hast du gesagt?'),
          ],
        );
      });

      await openDetail(tester, bundleName);

      final body = tester
          .widget<SelectableText>(find.byKey(const Key('nui-transcript')))
          .textSpan!
          .toPlainText();
      expect(body, '0:00  before the audio\n0:01  Was hast du gesagt?');
    });

    testWidgets('a provisional transcript is captioned but never line-marked',
        (tester) async {
      late String bundleName;
      await tester.runAsync(() async {
        // Provisional lines carry UTC stamps, not audio offsets — there is
        // nothing to match a window against, so none may be marked.
        bundleName = await seedNui(
          at: at,
          markedStart: at.subtract(const Duration(seconds: 4)),
          markedEnd: at,
          transcriptLines: [
            TranscriptLine(at.subtract(const Duration(seconds: 8)),
                at.subtract(const Duration(seconds: 2)), 'provisional line'),
          ],
        );
      });

      await openDetail(tester, bundleName);

      // Nothing is highlighted, so the caption names the time.
      expect(
          tester
              .widget<Text>(find.byKey(const Key('nui-marker-caption')))
              .data,
          'You had trouble following at 0:06. Play this moment starts 5 '
          'seconds earlier, so you hear what was said just before.');
      expect(find.byKey(const Key('nui-marker-band')), findsNothing);
      expect(markedLines(tester), isEmpty);
    });

  });

  group('decision on the review surface', () {
    testWidgets('an auto bundle shows who decided and the quoted evidence',
        (tester) async {
      // The operator could previously see THAT something was detected but
      // never WHY, which is what made a run of false positives unreviewable.
      late String name;
      await tester.runAsync(() async {
        name = await seedNui(
          at: DateTime.utc(2100, 1, 16, 0, 0, 0),
          fullTranscript: '[0:00–0:05] Was hast du gesagt?',
          decision: const NuiDecision(
            source: 'llm',
            latencyMs: 3590,
            evidence: 'Was hast du gesagt?',
          ),
        );
      });
      await tester.pumpWidget(MaterialApp(
          home: NuisScreen(
        store: store,
        reader: reader,
        writer: writer,
        playerFactory: StubSnippetPlayer.new,
        transcriptionService: _StubTranscriptionService(),
      )));
      await settleUntil(tester,
          () => find.byKey(Key('NUI-$name')).evaluate().isNotEmpty);
      await tester.tap(find.byKey(Key('NUI-$name')));
      await settleUntil(tester,
          () => find.byKey(const Key('nui-play')).evaluate().isNotEmpty);
      await expandTechnicalDetails(tester);

      expect(find.textContaining('llm'), findsWidgets);
      expect(find.textContaining('3590 ms'), findsOneWidget);
      expect(find.textContaining('Was hast du gesagt?'), findsWidgets);
    });

    testWidgets('a bundle without a decision shows no Decided by row',
        (tester) async {
      late String name;
      await tester.runAsync(() async {
        name = await seedNui(
          at: DateTime.utc(2100, 1, 16, 0, 1, 0),
          fullTranscript: '[0:00–0:05] irgendein Satz',
        );
      });
      await tester.pumpWidget(MaterialApp(
          home: NuisScreen(
        store: store,
        reader: reader,
        writer: writer,
        playerFactory: StubSnippetPlayer.new,
        transcriptionService: _StubTranscriptionService(),
      )));
      await settleUntil(tester,
          () => find.byKey(Key('NUI-$name')).evaluate().isNotEmpty);
      await tester.tap(find.byKey(Key('NUI-$name')));
      await settleUntil(tester,
          () => find.byKey(const Key('nui-play')).evaluate().isNotEmpty);
      await expandTechnicalDetails(tester);

      // No Decided by without a value, no Counted as NUI
      // row for the usual yes, no trigger row (the caption names it).
      expect(find.byKey(const Key('nui-decision-source')), findsNothing);
      expect(find.byKey(const Key('nui-snapshot-counted')), findsNothing);
      expect(find.textContaining('true'), findsNothing);
      expect(find.textContaining('Trigger:'), findsNothing);
      // SNR rows without commas or unit.
      expect(find.text('Signal-to-noise per band and chunk (dB)'),
          findsOneWidget);
      expect(
          tester
              .widget<SelectableText>(find.byKey(const Key('nui-snapshot-snr')))
              .data,
          // Right-aligned under the band lower edges.
          'Hz     125   210   354   595  1000  1682  2828  4757\n'
          '#1     1.0   2.0   3.0   4.0   5.0   6.0   7.0   8.0');
      // One unwrapped line per row, scrolling sideways, no letter spacing.
      expect(
          tester
              .widget<SingleChildScrollView>(
                  find.byKey(const Key('nui-snapshot-snr-scroll')))
              .scrollDirection,
          Axis.horizontal);
      expect(
          tester
              .widget<SelectableText>(find.byKey(const Key('nui-snapshot-snr')))
              .style
              ?.letterSpacing,
          0);
      final row = tester.getSize(find.byKey(const Key('nui-snapshot-snr')));
      final lineHeight = tester
          .getSize(find.text('Signal-to-noise per band and chunk (dB)'))
          .height;
      expect(row.height, lessThan(lineHeight * 2.6));
    });

    testWidgets('a manual flag shows no trigger row and no Decided by',
        (tester) async {
      late String name;
      await tester.runAsync(() async {
        name = await seedNui(
          at: DateTime.utc(2100, 1, 16, 0, 3, 0),
          trigger: NuiTrigger.manualflag,
          fullTranscript: '[0:00–0:05] irgendein Satz',
        );
      });
      await tester.pumpWidget(MaterialApp(
          home: NuisScreen(
        store: store,
        reader: reader,
        writer: writer,
        playerFactory: StubSnippetPlayer.new,
        transcriptionService: _StubTranscriptionService(),
      )));
      await settleUntil(tester,
          () => find.byKey(Key('NUI-$name')).evaluate().isNotEmpty);
      await tester.tap(find.byKey(Key('NUI-$name')));
      await settleUntil(tester,
          () => find.byKey(const Key('nui-play')).evaluate().isNotEmpty);
      await expandTechnicalDetails(tester);

      expect(find.textContaining('Trigger:'), findsNothing);
      expect(find.byKey(const Key('nui-decision-source')), findsNothing);
    });

    testWidgets('a fallback bundle shows WHICH fallback produced it',
        (tester) async {
      // `rule_fallback` on its own reads
      // the same whether the LLM was too slow or was never asked because it
      // was still busy with an earlier cycle. Reviewing a run of fallbacks
      // needs the difference on the bundle.
      late String name;
      await tester.runAsync(() async {
        name = await seedNui(
          at: DateTime.utc(2100, 1, 16, 0, 2, 0),
          fullTranscript: '[0:00–0:05] Hä?',
          decision: const NuiDecision(
            source: 'rule_fallback',
            latencyMs: 2,
            evidence: 'hä',
            reason: 'llm_busy',
          ),
        );
      });
      await tester.pumpWidget(MaterialApp(
          home: NuisScreen(
        store: store,
        reader: reader,
        writer: writer,
        playerFactory: StubSnippetPlayer.new,
        transcriptionService: _StubTranscriptionService(),
      )));
      await settleUntil(tester,
          () => find.byKey(Key('NUI-$name')).evaluate().isNotEmpty);
      await tester.tap(find.byKey(Key('NUI-$name')));
      await settleUntil(tester,
          () => find.byKey(const Key('nui-play')).evaluate().isNotEmpty);
      await expandTechnicalDetails(tester);

      expect(find.text('Decided by: rule_fallback (2 ms), reason: llm_busy'),
          findsOneWidget);
    });
  });

  group('feature flags', () {
    testWidgets(
        'NUIReviewTranscription off: no auto transcription run, no '
        'retry button; provisional transcript still renders', (tester) async {
      late String bundleName;
      await tester.runAsync(() async {
        bundleName = await seedNui(
          at: DateTime.utc(2100, 1, 2, 1, 0, 0),
          transcriptLines: [
            TranscriptLine(DateTime.utc(2100, 1, 2, 0, 59, 45),
                DateTime.utc(2100, 1, 2, 0, 59, 55), 'hello there'),
          ],
        );
      });

      final txnStub = _StubTranscriptionService();
      await tester.pumpWidget(MaterialApp(
          home: NuiDetailScreen(
        bundleName: bundleName,
        store: store,
        reader: reader,
        writer: writer,
        playerFactory: StubSnippetPlayer.new,
        transcriptionService: txnStub,
        nuiReviewTranscription: false,
      )));
      await settleUntil(tester,
          () => find.byKey(const Key('nui-play')).evaluate().isNotEmpty);

      expect(txnStub.calls, isEmpty); // never invoked
      expect(find.byKey(const Key('transcript-progress-line')), findsNothing);
      expect(find.byKey(const Key('transcript-retry')), findsNothing);
      expect(find.textContaining('hello there'), findsOneWidget);
    });

    testWidgets(
        'NUIReviewTranscription on (default) still auto-runs '
        'transcription', (tester) async {
      late String bundleName;
      await tester.runAsync(() async {
        bundleName = await seedNui(
          at: DateTime.utc(2100, 1, 2, 1, 0, 0),
          transcriptLines: [
            TranscriptLine(DateTime.utc(2100, 1, 2, 0, 59, 45),
                DateTime.utc(2100, 1, 2, 0, 59, 55), 'hello there'),
          ],
        );
      });

      final txnStub = _StubTranscriptionService();
      await tester.pumpWidget(MaterialApp(
          home: NuiDetailScreen(
        bundleName: bundleName,
        store: store,
        reader: reader,
        writer: writer,
        playerFactory: StubSnippetPlayer.new,
        transcriptionService: txnStub,
      )));
      await settleUntil(tester,
          () => find.byKey(const Key('nui-play')).evaluate().isNotEmpty);

      expect(txnStub.calls, [bundleName]);
    });

    testWidgets(
        'a retry-triggered failure with the flag off still shows no retry '
        'button', (tester) async {
      // Belt-and-braces: even if _transcribeError somehow got set while the
      // flag is off (impossible via the UI since no path calls
      // _runTranscription), the retry button must stay absent.
      late String bundleName;
      await tester.runAsync(() async {
        bundleName = await seedNui(at: DateTime.utc(2100, 1, 2, 1, 0, 0));
      });

      await tester.pumpWidget(MaterialApp(
          home: NuiDetailScreen(
        bundleName: bundleName,
        store: store,
        reader: reader,
        writer: writer,
        playerFactory: StubSnippetPlayer.new,
        transcriptionService: _StubTranscriptionService(),
        nuiReviewTranscription: false,
      )));
      await settleUntil(tester,
          () => find.byKey(const Key('nui-play')).evaluate().isNotEmpty);

      expect(find.byKey(const Key('transcript-retry')), findsNothing);
    });

    testWidgets('dataDeletion off removes the delete button', (tester) async {
      late String bundleName;
      await tester.runAsync(() async {
        bundleName = await seedNui(at: DateTime.utc(2100, 1, 2, 1, 0, 0));
      });

      await tester.pumpWidget(MaterialApp(
          home: NuiDetailScreen(
        bundleName: bundleName,
        store: store,
        reader: reader,
        writer: writer,
        playerFactory: StubSnippetPlayer.new,
        transcriptionService: _StubTranscriptionService(),
        dataDeletion: false,
      )));
      await settleUntil(tester,
          () => find.byKey(const Key('nui-play')).evaluate().isNotEmpty);

      expect(find.byKey(const Key('nui-delete')), findsNothing);
    });

    testWidgets('dataDeletion on (default) shows the delete button',
        (tester) async {
      late String bundleName;
      await tester.runAsync(() async {
        bundleName = await seedNui(at: DateTime.utc(2100, 1, 2, 1, 0, 0));
      });

      await tester.pumpWidget(MaterialApp(
          home: NuiDetailScreen(
        bundleName: bundleName,
        store: store,
        reader: reader,
        writer: writer,
        playerFactory: StubSnippetPlayer.new,
        transcriptionService: _StubTranscriptionService(),
      )));
      await settleUntil(tester,
          () => find.byKey(const Key('nui-play')).evaluate().isNotEmpty);
      await tester.ensureVisible(find.byKey(const Key('nui-delete')));
      await settle(tester);

      expect(find.byKey(const Key('nui-delete')), findsOneWidget);
    });
  });

  group('recordings around this NUI',
      () {
    final sessionStart = DateTime.utc(2026, 1, 15, 19, 0, 0);
    // Three contiguous 60 s cycles ending at 19:01:30, 19:02:30, 19:03:30.
    final ends = [
      DateTime.utc(2026, 1, 15, 19, 1, 30),
      DateTime.utc(2026, 1, 15, 19, 2, 30),
      DateTime.utc(2026, 1, 15, 19, 3, 30),
    ];

    late SessionRecorder recorder;

    setUp(() {
      recorder = SessionRecorder(
        supportDirResolver: () async => tmp,
        encoder: _StubEncoder(),
      );
    });

    Future<void> recordSession() async {
      await recorder.beginSession(sessionStart);
      for (final end in ends) {
        await recorder.recordCycle(
          snippet: AudioSnippet(
            samples: List<int>.filled(1600, 3),
            sampleRateHz: 16000,
            capturedAt: end,
          ),
          windowStart: end.subtract(const Duration(seconds: 60)),
          windowEnd: end,
          outcome: SessionRecorder.outcomeClean,
          rawTranscript: 'cycle ending ${end.second}',
        );
      }
      await recorder.drain();
    }

    Future<void> pumpDetail(WidgetTester tester, String bundleName) async {
      await tester.pumpWidget(MaterialApp(
          home: NuiDetailScreen(
        bundleName: bundleName,
        store: store,
        reader: reader,
        writer: writer,
        playerFactory: StubSnippetPlayer.new,
        transcriptionService: _StubTranscriptionService(),
        sessionRecorder: recorder,
        cycleFlagger: CycleFlagger(
          supportDirResolver: () async => tmp,
          writer: NuiWriter(supportDirResolver: () async => tmp),
          settingsLoader: () async => const AppSettings(nuiPersistenceEnabled: true),
        ),
      )));
      await settleUntil(tester,
          () => find.byKey(const Key('nui-play')).evaluate().isNotEmpty);
    }

    Key contextKey(DateTime end) =>
        Key('nui-context-${SessionRecorder.stamp(end)}');

    /// This section lands after a directory walk and one read per listed
    /// cycle, which is well past this file's default three-second wait.
    Future<void> waitForContext(WidgetTester tester, DateTime end) =>
        settleUntil(tester, () => find.byKey(contextKey(end)).evaluate().isNotEmpty,
            timeout: const Duration(seconds: 20));

    testWidgets('the cycle that fired is listed with the one before and '
        'the one after', (tester) async {
      late String bundleName;
      await tester.runAsync(() async {
        await recordSession();
        bundleName = await seedNui(at: ends[1]);
      });

      await pumpDetail(tester, bundleName);
      await waitForContext(tester, ends[1]);

      expect(find.text('Recordings around this NUI'), findsOneWidget);
      expect(find.byKey(contextKey(ends[0])), findsOneWidget);
      expect(find.byKey(contextKey(ends[1])), findsOneWidget);
      expect(find.byKey(contextKey(ends[2])), findsOneWidget);
      final firedRow = tester.widget<ListTile>(find.byKey(
          Key('nui-context-row-${SessionRecorder.stamp(ends[1])}')));
      expect((firedRow.subtitle! as Text).data, contains('(this NUI)'),
          reason: 'the cycle the NUI fired on is named as such');
      final beforeRow = tester.widget<ListTile>(find.byKey(
          Key('nui-context-row-${SessionRecorder.stamp(ends[0])}')));
      expect((beforeRow.subtitle! as Text).data, isNot(contains('this NUI')));
    });

    testWidgets('the first cycle of a session has nothing before it',
        (tester) async {
      late String bundleName;
      await tester.runAsync(() async {
        await recordSession();
        bundleName = await seedNui(at: ends.first);
      });

      await pumpDetail(tester, bundleName);
      await waitForContext(tester, ends.first);

      expect(find.byKey(contextKey(ends[0])), findsOneWidget);
      expect(find.byKey(contextKey(ends[1])), findsOneWidget);
      expect(find.byKey(contextKey(ends[2])), findsNothing,
          reason: 'only the immediate neighbours are offered');
    });

    testWidgets('a bundle with no stored cycle renders no section',
        (tester) async {
      late String bundleName;
      await tester.runAsync(() async {
        await recordSession();
        // Ten minutes after the session: no cycle was judged at that second.
        bundleName = await seedNui(at: DateTime.utc(2026, 1, 15, 19, 13, 30));
      });

      await pumpDetail(tester, bundleName);
      // Deliberately burn more time than a section ever needs to appear, so
      // "absent" here means absent rather than merely slow.
      await settleUntil(tester, () => false,
          timeout: const Duration(seconds: 5));

      expect(find.text('Recordings around this NUI'), findsNothing);
      expect(find.byKey(contextKey(ends[1])), findsNothing);
    });

    testWidgets('a flag made from a recording finds its own cycle',
        (tester) async {
      late String bundleName;
      await tester.runAsync(() async {
        await recordSession();
        final index = await recorder.indexCycles();
        final cycle =
            await RecordedCycle.read(index[SessionRecorder.stamp(ends[1])]!);
        final flagger = CycleFlagger(
          supportDirResolver: () async => tmp,
          writer: NuiWriter(supportDirResolver: () async => tmp),
          settingsLoader: () async => const AppSettings(nuiPersistenceEnabled: true),
        );
        // Flagged 12 s into the cycle, so the bundle's own stamp is NOT the
        // cycle's window end: only `source_cycle` can resolve this one.
        final result = await flagger.flag(
          cycle: cycle,
          position: const Duration(seconds: 12),
          store: store,
        );
        bundleName = result.bundleName;
      });

      await pumpDetail(tester, bundleName);
      await waitForContext(tester, ends[1]);

      expect(find.byKey(contextKey(ends[0])), findsOneWidget);
      expect(find.byKey(contextKey(ends[2])), findsOneWidget);
    });

    testWidgets('a context row opens that recording', (tester) async {
      late String bundleName;
      await tester.runAsync(() async {
        await recordSession();
        bundleName = await seedNui(at: ends[1]);
      });

      await pumpDetail(tester, bundleName);
      await waitForContext(tester, ends[0]);

      await tester.tap(find.byKey(contextKey(ends[0])));
      await settleUntil(
          tester, () => find.byKey(const Key('cycle-window')).evaluate().isNotEmpty,
          timeout: const Duration(seconds: 20));

      expect(find.text('Recorded cycle'), findsOneWidget);
      expect(
          tester
              .widget<SelectableText>(find.byKey(const Key('cycle-transcript')))
              .data,
          'cycle ending 30');
    });
  });
}
