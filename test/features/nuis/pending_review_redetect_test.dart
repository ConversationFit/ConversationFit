import 'dart:io';

import 'package:conversationfit/features/comprehension/comprehension_classifier.dart';
import 'package:conversationfit/features/nuis/cycle_redetector.dart';
import 'package:conversationfit/features/nuis/nui_reader.dart';
import 'package:conversationfit/features/nuis/nui_transcription_service.dart';
import 'package:conversationfit/features/nuis/pending_pass_store.dart';
import 'package:conversationfit/features/nuis/pending_review_runner.dart';
import 'package:conversationfit/features/nuis/session_recorder.dart';
import 'package:conversationfit/features/nuis/snippet_encoder.dart';
import 'package:conversationfit/features/stt/whisper_stt_engine.dart'
    show whisperThreads;
import 'package:flutter_test/flutter_test.dart';

class _EmptyReader implements NuiReader {
  @override
  Future<List<NuiSummary>> listNuis() async => const [];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Records which model path each cycle took; never downloads.
class _Service implements NuiTranscriptionService {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

  final bool turboStaged;
  final List<String> review = [];
  final List<String> turbo = [];
  final List<int?> threads = [];
  void Function()? afterFirst;

  _Service({required this.turboStaged});

  @override
  Future<bool> isTurboModelStaged() async => turboStaged;

  @override
  Future<String> transcribeCycle({
    required String cycleDirPath,
    required String audioPath,
    required String audioFormat,
    int? threads,
  }) async {
    this.threads.add(threads);
    review.add(cycleDirPath);
    afterFirst?.call();
    return 'review text';
  }

  @override
  Future<String> transcribeCycleWithTurbo({
    required String cycleDirPath,
    required String audioPath,
    required String audioFormat,
    void Function(int received, int? total)? onDownload,
    int? threads,
  }) async {
    this.threads.add(threads);
    turbo.add(cycleDirPath);
    afterFirst?.call();
    return 'turbo text';
  }
}

class _Redetector implements CycleRedetector {
  final List<(String, String)> calls = [];

  @override
  Future<String?> redetect(RecordedCycle cycle, String transcript) async {
    calls.add((cycle.ref.cycleName, transcript));
    return null;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late Directory tmp;
  final since = DateTime.utc(2026, 1, 15, 19, 0, 0);

  setUp(() => tmp = Directory.systemTemp.createTempSync('redetect_runner'));
  tearDown(() => tmp.deleteSync(recursive: true));

  RecordedCycleRef ref(String stamp, String outcome) {
    final dir = Directory('${tmp.path}/$stamp-$outcome')
      ..createSync(recursive: true);
    return RecordedCycleRef(
      sessionName: '20260115T190000Z',
      cycleName: '$stamp-$outcome',
      stamp: stamp,
      outcome: outcome,
      dirPath: dir.path,
    );
  }

  Future<RecordedCycle> read(RecordedCycleRef r,
      {Duration? speech = const Duration(seconds: 10),
      bool audio = true,
      String? review,
      String? turbo}) async {
    if (audio) File('${r.dirPath}/audio.wav').writeAsBytesSync([0, 0]);
    return RecordedCycle(
      ref: r,
      windowStart: r.windowEndFromName,
      windowEnd: r.windowEndFromName,
      outcome: r.outcome,
      detectedSpeech: speech,
      gateReason: null,
      difficulty: null,
      transcript: '',
      reviewTranscript: review,
      turboTranscript: turbo,
      audioPath: '${r.dirPath}/audio.wav',
      audioFormat: EncodeResult.formatWav,
    );
  }

  final older = ['20260115T190130Z', SessionRecorder.outcomeClean];
  final newer = ['20260115T190230Z', SessionRecorder.outcomeDifficult];

  PendingReviewRunner build(_Service service, _Redetector det,
      List<RecordedCycleRef> refs,
      {Future<RecordedCycle> Function(RecordedCycleRef)? reader,
      List<List<String>>? cleaned,
      List<String>? cfit,
      PendingPassStore? store,
      }) {
    final runner = PendingReviewRunner(
      pendingStore: store,
      reader: _EmptyReader(),
      service: service,
      cycleLister: () async => refs,
      cycleReader: reader ?? read,
      redetector: det,
      cfit: cfit?.add,
      cycleCleanup: cleaned == null
          ? null
          : (finished) async =>
              cleaned.add([for (final r in finished) r.cycleName]),
    );
    addTearDown(runner.dispose);
    return runner;
  }

  test('every speech cycle runs newest first, with Turbo when staged and the '
      'redetection sees the transcript', () async {
    final a = ref(older[0], older[1]);
    final b = ref(newer[0], newer[1]);
    final fired = ref('20260115T190330Z', SessionRecorder.outcomeFired);
    final gated = ref('20260115T190430Z', SessionRecorder.outcomeSpeechGated);
    final service = _Service(turboStaged: true);
    final det = _Redetector();
    final runner = build(service, det, [a, fired, b, gated]);

    await runner.runPending(since: since);

    expect(service.turbo, [b.dirPath, a.dirPath]);
    expect(service.review, isEmpty);
    expect(det.calls.map((c) => c.$1), [b.cycleName, a.cycleName]);
    expect(det.calls.first.$2, 'turbo text');
    expect(runner.progress.value, ReviewProgress.idle);
  });

  test('without Turbo the review model is used and nothing is downloaded',
      () async {
    final a = ref(older[0], older[1]);
    final service = _Service(turboStaged: false);
    final det = _Redetector();
    final runner = build(service, det, [a]);

    await runner.runPending(since: since);

    expect(service.turbo, isEmpty);
    expect(service.review, [a.dirPath]);
    expect(det.calls.single.$2, 'review text');
  });

  test('more candidates than the Turbo cap use the review model for all',
      () async {
    final refs = [
      for (var i = 0; i <= PendingReviewRunner.turboMaxCycles; i++)
        ref('20260115T19${(10 + i).toString()}00Z', newer[1]),
    ];
    final service = _Service(turboStaged: true);
    await build(service, _Redetector(), refs).runPending(since: since);

    expect(service.turbo, isEmpty);
    expect(service.review.length, PendingReviewRunner.turboMaxCycles + 1);
  });

  test('exactly the Turbo cap still uses Turbo', () async {
    final refs = [
      for (var i = 0; i < PendingReviewRunner.turboMaxCycles; i++)
        ref('20260115T19${(10 + i).toString()}00Z', newer[1]),
    ];
    final service = _Service(turboStaged: true);
    await build(service, _Redetector(), refs).runPending(since: since);

    expect(service.turbo.length, PendingReviewRunner.turboMaxCycles);
    expect(service.review, isEmpty);
  });

  test('cycles without speech or without stored audio are skipped',
      () async {
    final thin = ref(older[0], older[1]);
    final noAudio = ref(newer[0], newer[1]);
    final service = _Service(turboStaged: true);
    final det = _Redetector();
    final runner = build(service, det, [thin, noAudio],
        reader: (r) => r == thin
            ? read(r, speech: const Duration(seconds: 1))
            : read(r, audio: false));

    await runner.runPending(since: since);

    expect(service.turbo, isEmpty);
    expect(det.calls, isEmpty);
  });

  test('an existing Turbo transcript is judged without a new decode',
      () async {
    final a = ref(older[0], older[1]);
    final service = _Service(turboStaged: true);
    final det = _Redetector();
    final runner = build(service, det, [a],
        reader: (r) => read(r, turbo: 'done'));

    await runner.runPending(since: since);

    expect(service.turbo, isEmpty);
    expect(det.calls.single.$2, 'done');
  });

  test('a staged Turbo makes its own transcript next to a review one',
      () async {
    final a = ref(older[0], older[1]);
    final service = _Service(turboStaged: true);
    final det = _Redetector();
    final runner = build(service, det, [a],
        reader: (r) => read(r, review: 'small text'));

    await runner.runPending(since: since);

    expect(service.turbo, [a.dirPath]);
    expect(det.calls.single.$2, 'turbo text');
  });

  test('without Turbo a review transcript is reused', () async {
    final a = ref(older[0], older[1]);
    final service = _Service(turboStaged: false);
    final det = _Redetector();
    final runner = build(service, det, [a],
        reader: (r) => read(r, review: 'small text'));

    await runner.runPending(since: since);

    expect(service.review, isEmpty);
    expect(det.calls.single.$2, 'small text');
  });

  test('the Turbo file wins over the review file and nothing is decoded',
      () async {
    final a = ref(older[0], older[1]);
    final service = _Service(turboStaged: true);
    final det = _Redetector();
    final runner = build(service, det, [a],
        reader: (r) => read(r, review: 'small text', turbo: 'turbo file'));

    await runner.runPending(since: since);

    expect(service.turbo, isEmpty);
    expect(service.review, isEmpty);
    expect(det.calls.single.$2, 'turbo file');
  });

  test('live capture has priority: the pass yields and the next pass '
      'resumes the rest', () async {
    final a = ref(older[0], older[1]);
    final b = ref(newer[0], newer[1]);
    final service = _Service(turboStaged: true);
    final det = _Redetector();
    final runner = build(service, det, [a, b]);
    var capturing = false;
    runner.captureActive = () => capturing;
    service.afterFirst = () => capturing = true;

    await runner.runPending(since: since);

    expect(service.turbo, [b.dirPath], reason: 'only the newest ran');
    expect(runner.progress.value, ReviewProgress.idle);

    capturing = false;
    service.afterFirst = null;
    // The next stop bounds its pass at a later session start; the yielded
    // work is still covered.
    await runner.runPending(since: DateTime.utc(2026, 1, 15, 20));
    expect(service.turbo, [b.dirPath, b.dirPath, a.dirPath]);
  });

  test('a pass does not even start while capture is running', () async {
    final a = ref(older[0], older[1]);
    final service = _Service(turboStaged: true);
    final runner = build(service, _Redetector(), [a]);
    runner.captureActive = () => true;

    await runner.runPending(since: since);

    expect(service.turbo, isEmpty);
    expect(service.review, isEmpty);
  });

  group('after-stop log lines', () {
    test('start line carries candidate and skip counts, one line per step',
        () async {
      final a = ref(older[0], older[1]);
      final b = ref(newer[0], newer[1]);
      final fired = ref('20260115T190330Z', SessionRecorder.outcomeFired);
      final gated = ref('20260115T190430Z', SessionRecorder.outcomeSpeechGated);
      final thin = ref('20260115T190530Z', SessionRecorder.outcomeClean);
      final noAudio = ref('20260115T190630Z', SessionRecorder.outcomeClean);
      final lines = <String>[];
      final runner = build(
          _Service(turboStaged: true), _Redetector(), [a, b, fired, gated, thin, noAudio],
          cfit: lines,
          reader: (r) => r == thin
              ? read(r, speech: const Duration(seconds: 1))
              : read(r, audio: r != noAudio));

      await runner.runPending(since: since);

      expect(lines.first,
          'after-stop start bundles=0 cycles=6 redetect_candidates=2 '
          'skipped_fired=1 skipped_gated=1 skipped_no_audio=1 '
          'skipped_short_speech=1');
      final steps = lines.skip(1).toList();
      expect(steps, hasLength(2));
      for (final l in steps) {
        expect(l, startsWith('after-stop kind=redetect model=turbo '));
        expect(l, contains('transcribe_ms='));
        expect(l, contains('detected=no'));
      }
    });

    test('an empty pass still logs its start line', () async {
      final lines = <String>[];
      final runner =
          build(_Service(turboStaged: true), _Redetector(), [], cfit: lines);
      await runner.runPending(since: since);
      expect(lines.single, startsWith('after-stop start bundles=0 cycles=0 '));
    });
  });

  test('Classification import is used by the redetector type', () {
    expect(const Classification(trouble: false, source: 's', latencyMs: 0)
        .trouble, isFalse);
  });

  group('cycle audio cleanup', () {
    test('a finished pass hands every cycle of the session over, also the '
        'ones that were not candidates', () async {
      final a = ref(older[0], older[1]);
      final gated = ref('20260115T190430Z', SessionRecorder.outcomeSpeechGated);
      final fired = ref('20260115T190330Z', SessionRecorder.outcomeFired);
      final before = ref('20260115T185900Z', SessionRecorder.outcomeClean);
      final cleaned = <List<String>>[];
      final runner = build(_Service(turboStaged: true), _Redetector(),
          [a, gated, fired, before],
          cleaned: cleaned);

      await runner.runPending(since: since);

      expect(cleaned, hasLength(1));
      expect(cleaned.single.toSet(),
          {a.cycleName, gated.cycleName, fired.cycleName},
          reason: 'cycles before the session are not offered');
    });

    test('a cycle whose step failed is kept', () async {
      final a = ref(older[0], older[1]);
      final b = ref(newer[0], newer[1]);
      final cleaned = <List<String>>[];
      final runner = build(_Service(turboStaged: true), _Redetector(), [a, b],
          reader: (r) => r == a
              ? Future<RecordedCycle>.error(StateError('x'))
              : read(r),
          cleaned: cleaned);

      await runner.runPending(since: since);

      expect(cleaned.single, [b.cycleName],
          reason: 'an unreadable cycle is not final');
    });

    test('nothing is offered while the pass is yielded or capture runs',
        () async {
      final a = ref(older[0], older[1]);
      final b = ref(newer[0], newer[1]);
      final cleaned = <List<String>>[];
      final service = _Service(turboStaged: true);
      final runner = build(service, _Redetector(), [a, b], cleaned: cleaned);
      var capturing = false;
      runner.captureActive = () => capturing;
      service.afterFirst = () => capturing = true;

      await runner.runPending(since: since);
      expect(cleaned, isEmpty, reason: 'b is done, a is still queued');

      await runner.runPending(since: since);
      expect(cleaned, isEmpty, reason: 'capture is running');
    });
  });

  test('after-stop transcription uses the live thread count, Turbo or review',
      () async {
    final a = ref(older[0], older[1]);
    final b = ref(newer[0], newer[1]);
    final turbo = _Service(turboStaged: true);
    await build(turbo, _Redetector(), [a, b]).runPending(since: since);
    expect(turbo.threads, [whisperThreads, whisperThreads]);
    final review = _Service(turboStaged: false);
    await build(review, _Redetector(), [a, b]).runPending(since: since);
    expect(review.threads, [whisperThreads, whisperThreads]);
    expect(PendingReviewRunner.afterStopThreads, whisperThreads);
  });

  group('resume after the process was killed', () {
    late PendingPassStore store;
    setUp(() => store = PendingPassStore(
        supportDirResolver: () async => tmp));

    test('a pass that did not finish is resumed by the next process',
        () async {
      final a = ref(older[0], older[1]);
      final b = ref(newer[0], newer[1]);
      final killed = _Service(turboStaged: false);
      var captureNow = false;
      final first = build(killed, _Redetector(), [a, b], store: store);
      // The first process stops after one step (capture takes over), which
      // leaves the bound on disk exactly as a kill does.
      killed.afterFirst = () => captureNow = true;
      first.captureActive = () => captureNow;
      await first.runPending(since: since);
      expect(killed.review.length, 1);
      expect(await store.read(), since);

      final second = _Service(turboStaged: false);
      final det = _Redetector();
      final next = build(second, det, [a, b], store: store);
      expect(await next.resumePending(), isTrue);
      await next.runPending(); // joins the resumed pass
      expect(second.review.length, 2);
      expect(await store.read(), isNull, reason: 'cleared once finished');
    });

    test('a finished pass leaves nothing to resume', () async {
      final a = ref(older[0], older[1]);
      final runner = build(_Service(turboStaged: false), _Redetector(), [a],
          store: store);
      await runner.runPending(since: since);
      expect(await store.read(), isNull);
      expect(await runner.resumePending(), isFalse);
    });

    test('an earlier pending bound is kept', () async {
      await store.mark(since);
      await store.mark(since.add(const Duration(hours: 1)));
      expect(await store.read(), since);
    });

    test('a corrupt file reads as nothing pending', () async {
      File('${tmp.path}/pending_pass.json').writeAsStringSync('{not json');
      expect(await store.read(), isNull);
    });
  });
}
