import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:conversationfit/features/audio_capture/audio_buffer.dart';
import 'package:conversationfit/features/audio_capture/ring_buffer.dart';
import 'package:conversationfit/features/nuis/cycle_flagger.dart';
import 'package:conversationfit/features/nuis/nui_reader.dart';
import 'package:conversationfit/features/nuis/nui_transcription_service.dart';
import 'package:conversationfit/features/nuis/nui_writer.dart';
import 'package:conversationfit/features/nuis/session_recorder.dart';
import 'package:conversationfit/features/nuis/snippet_encoder.dart';
import 'package:conversationfit/features/nuis/snippet_player.dart';
import 'package:conversationfit/features/settings/app_settings.dart';
import 'package:conversationfit/features/storage/analysis_store.dart';
import 'package:conversationfit/ui/recorded_cycle_screen.dart';

class _StubEncoder implements SnippetEncoder {
  @override
  Future<EncodeResult> encodeToFile({
    required List<int> samples,
    required int sampleRateHz,
    required String outPathWithoutExtension,
  }) async {
    final path = '$outPathWithoutExtension.m4a';
    await File(path).writeAsBytes(List<int>.filled(256, 9), flush: true);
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
    // No-isolate factory on purpose: this screen writes to the store from
    // inside the widget's own callbacks, i.e. from the FakeAsync zone, and
    // the isolate factory's port replies landing in a zone the test has
    // already finished with crashed the test shell outright.
    return databaseFactoryFfiNoIsolate.openDatabase(
      path,
      options: OpenDatabaseOptions(
          version: version, onCreate: onCreate, onUpgrade: onUpgrade),
    );
  }
}

/// Same convention as the other UI tests: widget tests run in a FakeAsync
/// zone while dart:io and sqflite-FFI complete on the real event loop.
Future<void> settle(WidgetTester tester,
    {Duration grace = const Duration(milliseconds: 120)}) async {
  await tester.runAsync(() => Future<void>.delayed(grace));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

/// One [settle] advances the screen by roughly one `await`, because each
/// I/O continuation is a microtask the next pump flushes. Reading a cycle
/// is several of those and writing a bundle (settings, copy, two writes,
/// rename, the store insert, the retention pass) is dozens, so every
/// assertion waits for the state it is about rather than for a fixed number
/// of frames — the helper `test/ui/nuis_screen_test.dart` uses, with a
/// short grace per iteration so a flag's chain of awaits fits the budget on
/// a loaded machine.
Future<void> settleUntil(WidgetTester tester, bool Function() condition,
    {Duration timeout = const Duration(seconds: 20)}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition() && DateTime.now().isBefore(deadline)) {
    await settle(tester, grace: const Duration(milliseconds: 15));
  }
}

bool _present(Key key) => find.byKey(key).evaluate().isNotEmpty;

/// True only once the transcript of the cycle now open reads [text]. Written
/// presence-safe on purpose: while a step reloads, the body is a spinner and
/// the transcript widget is not in the tree at all.
bool _transcriptIs(WidgetTester tester, String text) {
  final finder = find.byKey(const Key('cycle-transcript'));
  if (finder.evaluate().isEmpty) return false;
  return tester.widget<SelectableText>(finder).data == text;
}

String two(int v) => v.toString().padLeft(2, '0');

void main() {
  late Directory tmp;
  late AnalysisStore store;
  late SessionRecorder recorder;
  late CycleFlagger flagger;
  late StubSnippetPlayer player;

  final sessionStart = DateTime.utc(2026, 1, 15, 19, 0, 0);
  final windowStart = DateTime.utc(2026, 1, 15, 19, 0, 30);
  final windowEnd = DateTime.utc(2026, 1, 15, 19, 1, 30);

  Future<Directory> resolver() async => tmp;

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('recorded_cycle_screen_test');
    store = AnalysisStore(
      backend: _FfiBackend(),
      keyProvider: () async => 'recorded-cycle-key',
      path: '${tmp.path}/analysis.db',
    );
    await store.open();
    recorder = SessionRecorder(
      supportDirResolver: resolver,
      encoder: _StubEncoder(),
    );
    flagger = CycleFlagger(
      // A FRESH resolver closure per test, deliberately: `NuiWriter` keys
      // its serial chain on resolver identity, and one closure shared across
      // widget tests leaves the chain attached to a FakeAsync zone that is
      // already dead, wedging the next test's retention pass forever (the
      // failure mode `nui_writer.dart` documents on `_serialTails`).
      supportDirResolver: () async => tmp,
      writer: NuiWriter(supportDirResolver: () async => tmp),
      settingsLoader: () async => const AppSettings(nuiPersistenceEnabled: true),
    );
    player = StubSnippetPlayer();
  });

  tearDown(() async {
    await store.close();
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  Future<RecordedCycleRef> recordCycle({
    String outcome = SessionRecorder.outcomeClean,
    String transcript = 'ich habe dich nicht verstanden',
    String? gateReason,
    double? rmsDbfs = -24,
    Duration detectedSpeech = const Duration(milliseconds: 4200),
    String? mic = 'wired headset',
    int? sttMs,
    String? sttModel,
  }) async {
    await recorder.beginSession(sessionStart);
    await recorder.recordCycle(
      snippet: AudioSnippet(
        samples: List<int>.filled(1600, 3),
        sampleRateHz: 16000,
        capturedAt: windowEnd,
      ),
      windowStart: windowStart,
      windowEnd: windowEnd,
      outcome: outcome,
      detectedSpeech: detectedSpeech,
      gateReason: gateReason,
      rawTranscript: transcript,
      rmsDbfs: rmsDbfs,
      difficulty: false,
      mic: mic,
      sttMs: sttMs,
      sttModel: sttModel,
    );
    await recorder.drain();
    return (await recorder.indexCycles())[SessionRecorder.stamp(windowEnd)]!;
  }

  Future<void> pumpScreen(
    WidgetTester tester,
    RecordedCycleRef ref, {
    void Function(String bundleName)? onOpenNui,
    NuiTranscriptionService? transcriptionService,
  }) async {
    await tester.pumpWidget(MaterialApp(
      home: RecordedCycleScreen(
        transcriptionService: transcriptionService,
        cycleRef: ref,
        store: store,
        flagger: flagger,
        playerFactory: () => player,
        sessionRecorder: recorder,
        linker: CycleNuiLinker(reader: NuiReader(supportDirResolver: resolver)),
        onOpenNui: onOpenNui,
      ),
    ));
    await settleUntil(tester, () => _present(const Key('cycle-window')));
  }

  /// Three cycles in one session, ending at :30, :90 and :150 after the
  /// session start, so stepping has somewhere to go in both directions.
  Future<List<RecordedCycleRef>> recordThree() async {
    await recorder.beginSession(sessionStart);
    for (final second in [30, 90, 150]) {
      final end = sessionStart.add(Duration(seconds: second));
      await recorder.recordCycle(
        snippet: AudioSnippet(
          samples: List<int>.filled(1600, 3),
          sampleRateHz: 16000,
          capturedAt: end,
        ),
        windowStart: end.subtract(const Duration(seconds: 60)),
        windowEnd: end,
        outcome: SessionRecorder.outcomeClean,
        rawTranscript: 'cycle at $second',
      );
    }
    await recorder.drain();
    final index = await recorder.indexCycles();
    return index.bySession[SessionRecorder.stamp(sessionStart)]!;
  }

  /// Writes a real bundle through the production writer, so its name follows
  /// the same convention the linker reads back.
  Future<String> writeBundle(NuiTrigger trigger, DateTime pointOfTime) async {
    final bundle = await NuiWriter(
      supportDirResolver: () async => tmp,
      encoder: _StubEncoder(),
    ).capture(
      trigger: trigger,
      span: SpanRead(
        samples: List<int>.generate(10, (i) => i),
        sampleRateHz: 16000,
        requestedOffset: Duration.zero,
        requestedLength: const Duration(seconds: 60),
        coveredOffset: Duration.zero,
        coveredLength: const Duration(seconds: 60),
        clamped: false,
      ),
      pointOfTime: pointOfTime,
      transcriptLines: const [],
      difficulty: true,
      snrSeries: const [],
    );
    return bundle.bundleName;
  }

  bool enabled(WidgetTester tester, Key key) =>
      tester.widget<IconButton>(find.byKey(key)).onPressed != null;

  List<String> bundleNames() {
    final dir = Directory('${tmp.path}/${NuiWriter.nuisDirName}');
    if (!dir.existsSync()) return const [];
    return dir
        .listSync()
        .whereType<Directory>()
        .map((d) => d.path.split('/').last)
        .toList()
      ..sort();
  }

  testWidgets('the header states the window, outcome, speech and noise level',
      (tester) async {
    final ref = await tester.runAsync(recordCycle);

    await pumpScreen(tester, ref!);

    final localStart = windowStart.toLocal();
    final localEnd = windowEnd.toLocal();
    final windowLine =
        tester.widget<Text>(find.byKey(const Key('cycle-window'))).data!;
    expect(
        windowLine,
        contains('${two(localStart.hour)}:${two(localStart.minute)}:'
            '${two(localStart.second)}'));
    expect(
        windowLine,
        contains('${two(localEnd.hour)}:${two(localEnd.minute)}:'
            '${two(localEnd.second)}'));

    expect(tester.widget<Text>(find.byKey(const Key('cycle-outcome'))).data,
        contains('clean'));
    expect(tester.widget<Text>(find.byKey(const Key('cycle-speech'))).data,
        contains('4.2'));
    expect(tester.widget<Text>(find.byKey(const Key('cycle-noise'))).data,
        'Noise: loud');
    // The cycle names its microphone.
    expect(tester.widget<Text>(find.byKey(const Key('cycle-mic'))).data,
        'Mic: wired headset');
    expect(find.byKey(const Key('cycle-gate-reason')), findsNothing,
        reason: 'a classified cycle has no gate reason to state');
  });

  testWidgets('a cycle stored before the mic was reads not recorded',
      (tester) async {
    final ref = await tester.runAsync(() => recordCycle(mic: null));
    await pumpScreen(tester, ref!);
    expect(tester.widget<Text>(find.byKey(const Key('cycle-mic'))).data,
        'Mic: not recorded');
  });

  testWidgets('the live transcript renders verbatim', (tester) async {
    final ref = await tester.runAsync(recordCycle);

    await pumpScreen(tester, ref!);

    expect(
        tester
            .widget<SelectableText>(find.byKey(const Key('cycle-transcript')))
            .data,
        'ich habe dich nicht verstanden');
  });

  testWidgets('a gated cycle states its gate reason and has no transcript',
      (tester) async {
    final ref = await tester.runAsync(() => recordCycle(
          outcome: SessionRecorder.outcomeSpeechGated,
          transcript: '',
          gateReason: 'speech_gated',
          detectedSpeech: const Duration(milliseconds: 1200),
        ));

    await pumpScreen(tester, ref!);

    expect(tester.widget<Text>(find.byKey(const Key('cycle-gate-reason'))).data,
        contains('speech_gated'));
    // The measured speech against the minimum.
    expect(
        tester
            .widget<SelectableText>(find.byKey(const Key('cycle-transcript')))
            .data,
        'No live transcript: 1.2 s speech detected, minimum 2.0 s.');
    expect(tester.widget<Text>(find.byKey(const Key('cycle-outcome'))).data,
        'Outcome: no transcript: under 2 s speech');
    expect(find.byKey(const Key('cycle-transcribe')), findsOneWidget);
  });

  // The saved audio of a cycle without a live
  // transcript is transcribed on request, labelled as made after the fact.
  testWidgets('transcribe makes the after-the-fact transcript',
      (tester) async {
    final ref = await tester.runAsync(() => recordCycle(
          outcome: SessionRecorder.outcomeSpeechGated,
          transcript: '',
          gateReason: 'speech_gated',
          detectedSpeech: const Duration(milliseconds: 1200),
        ));
    final service = _CycleTranscriber();
    await pumpScreen(tester, ref!, transcriptionService: service);
    expect(find.text('Transcript made after the fact'), findsOneWidget);
    expect(tester.widget<Text>(find.byKey(const Key('cycle-review-transcript')))
        .data, 'none yet');

    await tester.tap(find.byKey(const Key('cycle-transcribe')));
    await settleUntil(tester,
        () => find.textContaining('synthetic words').evaluate().isNotEmpty);
    expect(service.calls, [ref.dirPath]);
    expect(
        tester
            .widget<SelectableText>(
                find.byKey(const Key('cycle-review-transcript')))
            .data,
        '[0:00–0:02] synthetic words');
    // The live transcript is left as it was.
    final live = File('${ref.dirPath}/transcript.txt');
    expect(live.existsSync() ? live.readAsStringSync().trim() : '', '');
    expect(find.text('Transcribe again'), findsOneWidget);
  });

  testWidgets('an unreliable cycle offers transcribe and says it was rejected',
      (tester) async {
    final ref = await tester.runAsync(() => recordCycle(
          outcome: SessionRecorder.outcomeTranscriptUnreliable,
          transcript: 'ja ja ja ja ja ja',
          gateReason: 'transcript_unreliable',
        ));
    final service = _CycleTranscriber();
    await pumpScreen(tester, ref!, transcriptionService: service);

    expect(find.text('Live transcript (rejected: unreliable)'),
        findsOneWidget);
    expect(find.text('ja ja ja ja ja ja'), findsOneWidget,
        reason: 'the rejected text stays visible');
    expect(find.text('Transcript made after the fact'), findsOneWidget);
    expect(find.text('Transcribe'), findsOneWidget);

    await tester.tap(find.byKey(const Key('cycle-transcribe')));
    await settleUntil(tester,
        () => find.textContaining('synthetic words').evaluate().isNotEmpty);
    expect(service.calls, [ref.dirPath]);
    expect(find.text('Transcribe again'), findsOneWidget);
  });

  testWidgets('the live heading names the model and its time', (tester) async {
    final ref = await tester
        .runAsync(() => recordCycle(sttMs: 10700, sttModel: 'base'));
    await pumpScreen(tester, ref!);
    expect(find.text('Live transcript (base, 10.7 s)'), findsOneWidget);
  });

  testWidgets('review and Turbo transcripts are separate sections with times',
      (tester) async {
    final ref = await tester.runAsync(recordCycle);
    File('${ref!.dirPath}/review_transcript.txt').writeAsStringSync(
        '# transcribed from audio: small-q5_1 x decode_ms=37200\n'
        '[0:00–0:02] small words\n');
    File('${ref.dirPath}/transcript_turbo.txt').writeAsStringSync(
        '# transcribed from audio: large-v3-turbo-q5_0 x decode_ms=286500\n'
        '[0:00–0:02] turbo words\n');
    await pumpScreen(tester, ref);
    expect(find.text('small (37.2 s)'), findsOneWidget);
    expect(find.text('Turbo, large-v3-turbo (286.5 s)'), findsOneWidget);
    expect(find.textContaining('small words'), findsOneWidget);
    expect(find.textContaining('turbo words'), findsOneWidget);
    expect(find.byKey(const Key('turbo-transcribe')), findsNothing);
  });

  testWidgets('a legacy review file holding Turbo shows as the Turbo section',
      (tester) async {
    final ref = await tester.runAsync(recordCycle);
    File('${ref!.dirPath}/review_transcript.txt').writeAsStringSync(
        '# transcribed from audio: large-v3-turbo-q5_0 x\n'
        '[0:00–0:02] legacy turbo\n');
    await pumpScreen(tester, ref);
    expect(find.text('Turbo, large-v3-turbo'), findsOneWidget);
    expect(find.byKey(const Key('cycle-turbo-transcript')), findsOneWidget);
    expect(find.byKey(const Key('turbo-transcribe')), findsNothing);
    // No empty review section beside the Turbo one.
    expect(find.byKey(const Key('cycle-review-heading')), findsNothing);
  });

  testWidgets('a reliable cycle keeps the plain heading', (tester) async {
    final ref = await tester.runAsync(recordCycle);
    await pumpScreen(tester, ref!);
    expect(find.text('Live transcript'), findsOneWidget);
  });

  group('Transcribe with Turbo',
      () {
    testWidgets('is offered on a reliable cycle with a live transcript',
        (tester) async {
      final ref = await tester.runAsync(recordCycle);
      await pumpScreen(tester, ref!, transcriptionService: _CycleTranscriber());
      expect(find.byKey(const Key('turbo-transcribe')), findsOneWidget);
      expect(find.byKey(const Key('cycle-transcribe')), findsNothing);
    });

    testWidgets('runs, shows the Turbo text and then hides', (tester) async {
      final ref = await tester.runAsync(recordCycle);
      final service = _CycleTranscriber();
      await pumpScreen(tester, ref!, transcriptionService: service);
      await tester.tap(find.byKey(const Key('turbo-transcribe')));
      await settleUntil(tester,
          () => find.textContaining('turbo words').evaluate().isNotEmpty);
      expect(service.turboCalls, [ref.dirPath]);
      expect(find.byKey(const Key('turbo-transcribe')), findsNothing);
    });

    testWidgets('asks before downloading; cancel leaves everything as it was',
        (tester) async {
      final ref = await tester.runAsync(recordCycle);
      final service = _CycleTranscriber()..turboStaged = false;
      await pumpScreen(tester, ref!, transcriptionService: service);
      await tester.tap(find.byKey(const Key('turbo-transcribe')));
      await settle(tester);
      expect(find.text('Download Turbo model (574 MB)?'), findsOneWidget);
      await tester.tap(find.byKey(const Key('turbo-download-cancel')));
      await settle(tester);
      expect(service.turboCalls, isEmpty);
      expect(find.byKey(const Key('turbo-transcribe')), findsOneWidget);
    });

    testWidgets('confirming the download starts the run', (tester) async {
      final ref = await tester.runAsync(recordCycle);
      final service = _CycleTranscriber()..turboStaged = false;
      await pumpScreen(tester, ref!, transcriptionService: service);
      await tester.tap(find.byKey(const Key('turbo-transcribe')));
      await settle(tester);
      await tester.tap(find.byKey(const Key('turbo-download-confirm')));
      await settleUntil(tester,
          () => find.textContaining('turbo words').evaluate().isNotEmpty);
      expect(service.turboCalls, [ref.dirPath]);
    });
  });

  testWidgets('a cycle with a live transcript offers no transcribe',
      (tester) async {
    final ref = await tester.runAsync(recordCycle);
    await pumpScreen(tester, ref!);
    expect(find.byKey(const Key('cycle-transcribe')), findsNothing);
  });

  testWidgets('play loads the cycle audio in place', (tester) async {
    final ref = await tester.runAsync(recordCycle);
    await pumpScreen(tester, ref!);

    await tester.tap(find.byKey(const Key('cycle-play')));
    await settle(tester);

    expect(player.playedPaths, ['${ref.dirPath}/audio.m4a']);
  });

  testWidgets('flagging an untouched cycle marks its window end',
      (tester) async {
    final ref = await tester.runAsync(recordCycle);
    await pumpScreen(tester, ref!);

    await tester.tap(find.byKey(const Key('cycle-flag-nui')));
    await settleUntil(tester, () => _present(const Key('cycle-flag-result')));

    expect(bundleNames(), ['20260115T190130Z-manualflag']);
    final events = await tester.runAsync(store.events);
    expect(events!, hasLength(1));
    expect(events.single.source, EventSource.user);
    expect(events.single.difficulty, isTrue);
    expect(events.single.nuiRef, '20260115T190130Z-manualflag');
  });

  testWidgets('flagging after listening marks the position reached',
      (tester) async {
    final ref = await tester.runAsync(recordCycle);
    await pumpScreen(tester, ref!);

    await tester.tap(find.byKey(const Key('cycle-play')));
    await settle(tester);
    player.emitDuration(const Duration(seconds: 60));
    player.emitPosition(const Duration(seconds: 12));
    await settle(tester);

    await tester.tap(find.byKey(const Key('cycle-flag-nui')));
    await settleUntil(tester, () => _present(const Key('cycle-flag-result')));

    expect(bundleNames(), ['20260115T190042Z-manualflag']);
    final snapshot = jsonDecode(File('${tmp.path}/'
                '${NuiWriter.nuisDirName}/20260115T190042Z-manualflag/'
                'snapshot.json')
            .readAsStringSync()) as Map<String, Object?>;
    expect(snapshot['marked_window'], {'start_ms': 12000, 'end_ms': 12000});
  });

  testWidgets('a successful flag confirms, names the bundle, and disables '
      'the button', (tester) async {
    final ref = await tester.runAsync(recordCycle);
    await pumpScreen(tester, ref!);

    await tester.tap(find.byKey(const Key('cycle-flag-nui')));
    await settleUntil(tester, () => _present(const Key('cycle-flag-result')));

    expect(find.text('Flagged as NUI'), findsOneWidget);
    expect(
        tester
            .widget<Text>(find.byKey(const Key('cycle-flag-result')))
            .data,
        contains('20260115T190130Z-manualflag'));
    final button =
        tester.widget<FilledButton>(find.byKey(const Key('cycle-flag-nui')));
    expect(button.onPressed, isNull);

    await tester.tap(find.byKey(const Key('cycle-flag-nui')));
    await settle(tester);
    expect(bundleNames(), hasLength(1),
        reason: 'the disabled button cannot write a second bundle');
  });

  testWidgets('the player is disposed with the screen', (tester) async {
    final ref = await tester.runAsync(recordCycle);
    await pumpScreen(tester, ref!);

    await tester.pumpWidget(const MaterialApp(home: SizedBox()));
    await settle(tester);

    expect(player.disposed, isTrue);
  });

  group('stepping through the session',
      () {
    testWidgets('a lone cycle can step nowhere', (tester) async {
      final ref = await tester.runAsync(recordCycle);

      await pumpScreen(tester, ref!);
      await settle(tester);

      expect(enabled(tester, const Key('cycle-prev')), isFalse);
      expect(enabled(tester, const Key('cycle-next')), isFalse);
    });

    testWidgets('the middle cycle steps both ways', (tester) async {
      final refs = await tester.runAsync(recordThree);

      await pumpScreen(tester, refs![1]);
      await settleUntil(tester, () => enabled(tester, const Key('cycle-next')));

      expect(enabled(tester, const Key('cycle-prev')), isTrue);
      expect(enabled(tester, const Key('cycle-next')), isTrue);
    });

    testWidgets('next moves to the following cycle and stops at the end',
        (tester) async {
      final refs = await tester.runAsync(recordThree);

      await pumpScreen(tester, refs![1]);
      await settleUntil(tester, () => enabled(tester, const Key('cycle-next')));
      await tester.tap(find.byKey(const Key('cycle-next')));
      await settleUntil(tester, () => _transcriptIs(tester, 'cycle at 150'));

      expect(enabled(tester, const Key('cycle-next')), isFalse,
          reason: 'the last cycle of the session has nothing after it');
      expect(enabled(tester, const Key('cycle-prev')), isTrue);
    });

    testWidgets('previous moves back to the earlier cycle', (tester) async {
      final refs = await tester.runAsync(recordThree);

      await pumpScreen(tester, refs![1]);
      await settleUntil(tester, () => enabled(tester, const Key('cycle-prev')));
      await tester.tap(find.byKey(const Key('cycle-prev')));
      await settleUntil(tester, () => _transcriptIs(tester, 'cycle at 30'));

      expect(enabled(tester, const Key('cycle-prev')), isFalse);
      expect(player.playedPaths, isEmpty,
          reason: 'stepping does not start playback by itself');
    });
  });

  group('the NUI this cycle belongs to', () {
    testWidgets('a cycle nothing was recorded for shows no link',
        (tester) async {
      final ref = await tester.runAsync(recordCycle);

      await pumpScreen(tester, ref!);
      await settle(tester);

      expect(find.byKey(const Key('cycle-nui-link')), findsNothing);
    });

    testWidgets('a cycle that fired says so and opens the NUI',
        (tester) async {
      final ref = await tester.runAsync(recordCycle);
      final name = await tester.runAsync(
          () => writeBundle(NuiTrigger.autodetected, windowEnd));
      String? opened;

      await pumpScreen(tester, ref!, onOpenNui: (n) => opened = n);
      await settleUntil(tester, () => _present(const Key('cycle-nui-link')));

      expect(
          tester.widget<Text>(find.byKey(const Key('cycle-nui-link'))).data,
          'This cycle fired an NUI: $name');

      await tester.tap(find.byKey(const Key('cycle-nui-link')));
      await settle(tester);
      expect(opened, name);
    });

    testWidgets('a cycle already flagged from its recording says that',
        (tester) async {
      final ref = await tester.runAsync(recordCycle);
      final flagged = await tester.runAsync(() async {
        final cycle = await RecordedCycle.read(ref!);
        return flagger.flag(cycle: cycle, store: store);
      });

      await pumpScreen(tester, ref!);
      await settleUntil(tester, () => _present(const Key('cycle-nui-link')));

      expect(
          tester.widget<Text>(find.byKey(const Key('cycle-nui-link'))).data,
          'Flagged as NUI: ${flagged!.bundleName}');
    });
  });
}

/// Writes the review file the way the service does, from synthetic text.
class _CycleTranscriber implements NuiTranscriptionService {
  final List<String> calls = [];
  bool turboStaged = true;
  final List<String> turboCalls = [];

  @override
  Future<bool> isTurboModelStaged() async => turboStaged;

  @override
  Future<String> transcribeCycleWithTurbo({
    required String cycleDirPath,
    required String audioPath,
    required String audioFormat,
    void Function(int received, int? total)? onDownload,
    int? threads,
  }) async {
    turboCalls.add(cycleDirPath);
    await File('$cycleDirPath/transcript_turbo.txt').writeAsString(
        '# transcribed from audio: large-v3-turbo-q5_0 x decode_ms=286500\n'
        '[0:00–0:02] turbo words\n');
    return '[0:00–0:02] turbo words';
  }

  @override
  Future<String> transcribeCycle({
    required String cycleDirPath,
    required String audioPath,
    required String audioFormat,
    int? threads,
  }) async {
    calls.add(cycleDirPath);
    await File('$cycleDirPath/review_transcript.txt').writeAsString(
        '# transcribed from audio: small-q5_1 x decode_ms=37200\n'
        '[0:00–0:02] synthetic words\n');
    return '[0:00–0:02] synthetic words';
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
