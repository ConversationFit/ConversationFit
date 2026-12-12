import 'dart:async';

import 'package:conversationfit/features/nuis/nui_reader.dart';
import 'package:conversationfit/features/nuis/nui_transcription_service.dart';
import 'package:conversationfit/features/nuis/nui_writer.dart';
import 'package:conversationfit/features/nuis/pending_review_runner.dart';
import 'package:conversationfit/features/nuis/session_recorder.dart';
import 'package:conversationfit/features/nuis/snippet_encoder.dart';
import 'package:flutter_test/flutter_test.dart';

/// One fixture bundle for [_FakeNuiReader]: a name plus whether its
/// transcript is still provisional. Bundles are handed to the reader in
/// the order [PendingReviewRunner] should see them (newest first) rather
/// than being re-sorted by the fake.
class _Bundle {
  final String name;
  final bool provisional;
  const _Bundle(this.name, {this.provisional = true});
}

/// Fake [NuiReader] (same "implement only the public surface" convention as
/// test/ui/nuis_screen_test.dart's `_StubTranscriptionService`): only
/// [listNuis] and [readNui] are public outside this library, so no
/// filesystem plumbing needs faking.
class _FakeNuiReader implements NuiReader {
  final List<_Bundle> bundles;
  final Set<String> unreadable;

  /// Every bundle name [readNui] was asked for, in order. The `since`
  /// filter is expected to run on the
  /// NAME, before any detail read, so a bounded pass never touches the 141
  /// older bundles it is not going to transcribe.
  final List<String> reads = [];

  _FakeNuiReader(this.bundles, {this.unreadable = const {}});

  @override
  Future<List<NuiSummary>> listNuis() async => [
        for (final b in bundles)
          NuiSummary(
            bundleName: b.name,
            timestamp: DateTime.utc(2026, 1, 15),
            trigger: NuiTrigger.autodetected,
          ),
      ];

  @override
  Future<NuiDetail> readNui(String bundleName) async {
    reads.add(bundleName);
    if (unreadable.contains(bundleName)) {
      throw StateError('unreadable: $bundleName');
    }
    final b = bundles.firstWhere((b) => b.name == bundleName);
    return NuiDetail(
      bundleName: b.name,
      audioPath: '/tmp/${b.name}/audio.wav',
      audioFormat: EncodeResult.formatWav,
      transcriptText: b.provisional ? '(provisional)' : '(full)',
      transcriptIsProvisional: b.provisional,
      snapshot: const {},
    );
  }
}

/// Fake [NuiTranscriptionService]. `manual: false` (default) resolves every
/// call immediately, or rejects it when the bundle name is in [throwFor].
/// `manual: true` leaves each call pending on a [Completer] the test drives
/// directly via [resolve], for tests that need to control interleaving.
class _FakeTranscriptionService implements NuiTranscriptionService {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

  /// Cycle directories [transcribeCycle] was asked for, in order.
  final List<String> cycleCalls = [];
  final Set<String> cycleThrowFor;

  @override
  Future<String> transcribeCycle({
    required String cycleDirPath,
    required String audioPath,
    required String audioFormat,
    int? threads,
  }) {
    cycleCalls.add(cycleDirPath);
    if (cycleThrowFor.contains(cycleDirPath)) {
      return Future<String>.error(Exception('boom: $cycleDirPath'));
    }
    return Future<String>.value('cycle:$cycleDirPath');
  }

  final List<String> calls = [];
  final Set<String> throwFor;
  final bool manual;
  final Map<String, Completer<String>> _pending = {};

  _FakeTranscriptionService({
    this.throwFor = const {},
    this.manual = false,
    this.cycleThrowFor = const {},
  });

  @override
  Future<String> transcribeBundle(String bundleName, {int? threads}) {
    calls.add(bundleName);
    if (manual) {
      final completer = Completer<String>();
      _pending[bundleName] = completer;
      return completer.future;
    }
    if (throwFor.contains(bundleName)) {
      return Future<String>.error(Exception('boom: $bundleName'));
    }
    return Future<String>.value('transcribed:$bundleName');
  }

  void resolve(String bundleName, [String text = 'ok']) =>
      _pending.remove(bundleName)!.complete(text);
}

void main() {
  group('PendingReviewRunner', () {
    test('only provisional bundles are transcribed, newest first', () async {
      final reader = _FakeNuiReader(const [
        _Bundle('b-new'),
        _Bundle('b-already-full', provisional: false),
        _Bundle('b-old'),
      ]);
      final service = _FakeTranscriptionService();
      final runner = PendingReviewRunner(reader: reader, service: service);
      addTearDown(runner.dispose);

      await runner.runPending();

      expect(service.calls, ['b-new', 'b-old'],
          reason: 'the default `canRun` lets every pass run; nothing in '
              'the app passes one');
    });

    test('a throwing bundle is skipped, the rest still run', () async {
      final reader = _FakeNuiReader(const [
        _Bundle('b1'),
        _Bundle('b2'),
        _Bundle('b3'),
      ]);
      final service = _FakeTranscriptionService(throwFor: {'b2'});
      final logs = <String>[];
      final runner = PendingReviewRunner(
        reader: reader,
        service: service,
        log: logs.add,
      );
      addTearDown(runner.dispose);

      await runner.runPending();

      expect(service.calls, ['b1', 'b2', 'b3']);
      expect(runner.progress.value, ReviewProgress.idle);
      expect(logs, isNotEmpty, reason: 'the failure is logged, not silent');
    });

    test(
        'a bundle whose detail cannot be read is skipped during listing, '
        'the rest still run', () async {
      final reader = _FakeNuiReader(
        const [_Bundle('b1'), _Bundle('b2'), _Bundle('b3')],
        unreadable: {'b2'},
      );
      final service = _FakeTranscriptionService();
      final logs = <String>[];
      final runner = PendingReviewRunner(
        reader: reader,
        service: service,
        log: logs.add,
      );
      addTearDown(runner.dispose);

      await runner.runPending();

      expect(service.calls, ['b1', 'b3'],
          reason: 'b2 never reached transcribeBundle at all');
      expect(logs, isNotEmpty, reason: 'the unreadable bundle is logged');
    });

    test('concurrent runPending calls share one run', () async {
      final reader = _FakeNuiReader(const [
        _Bundle('b1'),
        _Bundle('b2'),
      ]);
      final service = _FakeTranscriptionService(manual: true);
      final runner = PendingReviewRunner(reader: reader, service: service);
      addTearDown(runner.dispose);

      final first = runner.runPending();
      final second = runner.runPending();
      expect(identical(first, second), isTrue,
          reason: 'a run already in flight is joined, not duplicated');

      await Future<void>.delayed(Duration.zero);
      expect(service.calls, ['b1'],
          reason: 'only the first bundle has started');
      service.resolve('b1');
      await Future<void>.delayed(Duration.zero);
      expect(service.calls, ['b1', 'b2']);
      service.resolve('b2');

      await Future.wait([first, second]);
      expect(service.calls, ['b1', 'b2'],
          reason: 'still exactly one call per bundle across both joins');
    });

    test(
        'progress goes idle, running with done incrementing and current '
        'naming the bundle, then back to idle', () async {
      final reader = _FakeNuiReader(const [
        _Bundle('b1'),
        _Bundle('b2'),
      ]);
      final service = _FakeTranscriptionService(manual: true);
      final runner = PendingReviewRunner(reader: reader, service: service);
      addTearDown(runner.dispose);

      expect(runner.progress.value, ReviewProgress.idle);
      final seen = <ReviewProgress>[];
      runner.progress.addListener(() => seen.add(runner.progress.value));

      final run = runner.runPending();
      await Future<void>.delayed(Duration.zero);
      service.resolve('b1');
      await Future<void>.delayed(Duration.zero);
      service.resolve('b2');
      await run;

      expect(seen, [
        const ReviewProgress(running: true, total: 2, done: 0, current: 'b1'),
        const ReviewProgress(running: true, total: 2, done: 1, current: 'b1'),
        const ReviewProgress(running: true, total: 2, done: 1, current: 'b2'),
        const ReviewProgress(running: true, total: 2, done: 2, current: 'b2'),
        ReviewProgress.idle,
      ]);
    });

    test('canRun false skips everything, progress stays idle', () async {
      final reader = _FakeNuiReader(const [_Bundle('b1')]);
      final service = _FakeTranscriptionService();
      final logs = <String>[];
      final runner = PendingReviewRunner(
        reader: reader,
        service: service,
        canRun: () async => false,
        log: logs.add,
      );
      addTearDown(runner.dispose);

      await runner.runPending();

      expect(service.calls, isEmpty);
      expect(runner.progress.value, ReviewProgress.idle);
      expect(logs, isNotEmpty, reason: 'the skip is logged, not silent');
    });

    test('no pending bundles: no calls, progress stays idle', () async {
      final reader = _FakeNuiReader(const [
        _Bundle('b-already-full', provisional: false),
      ]);
      final service = _FakeTranscriptionService();
      final runner = PendingReviewRunner(reader: reader, service: service);
      addTearDown(runner.dispose);

      await runner.runPending();

      expect(service.calls, isEmpty);
      expect(runner.progress.value, ReviewProgress.idle);
    });
  });

  // An unbounded pass started
  // on stop queues every provisional bundle on the one serial STT chain, so
  // the operator's own request for the newest bundle waits behind older
  // decodes. `since` bounds the pass to the session
  // that just ended, by the bundle name's own UTC stamp.
  group('PendingReviewRunner since', () {
    /// Bundle names as `NuiWriter` writes them: a `yyyyMMddTHHmmssZ` stamp,
    /// an optional same-second collision counter, then the trigger suffix.
    const newest = '21000102T000200Z-autodetected';
    const atStart = '21000102T000100Z-manualflag';
    const collision = '21000102T000100Z-2-autodetected';
    const older = '21000102T000000Z-autodetected';
    const ancient = '21000101T000000Z-autodetected';

    test('only bundles stamped at or after `since` are transcribed, '
        'newest first', () async {
      final reader = _FakeNuiReader(const [
        _Bundle(newest),
        _Bundle(collision),
        _Bundle(atStart),
        _Bundle(older),
        _Bundle(ancient),
      ]);
      final service = _FakeTranscriptionService();
      final runner = PendingReviewRunner(reader: reader, service: service);
      addTearDown(runner.dispose);

      await runner.runPending(since: DateTime.utc(2100, 1, 2, 0, 1));

      expect(service.calls, [newest, collision, atStart],
          reason: 'the session start second itself is inside the session');
      expect(reader.reads, [newest, collision, atStart],
          reason: 'an out-of-session bundle is filtered by name, so its '
              'detail is never read');
    });

    test('a sub-second `since` still keeps a bundle stamped in the same '
        'second capture started in', () async {
      final reader = _FakeNuiReader(const [_Bundle(atStart)]);
      final service = _FakeTranscriptionService();
      final runner = PendingReviewRunner(reader: reader, service: service);
      addTearDown(runner.dispose);

      // The stamp is whole seconds, so a start instant 700 ms into the same
      // second must not exclude a bundle written 900 ms into it.
      await runner.runPending(
          since: DateTime.utc(2100, 1, 2, 0, 1, 0, 700));

      expect(service.calls, [atStart]);
    });

    test('a local-time `since` is compared in UTC', () async {
      final reader = _FakeNuiReader(const [_Bundle(newest), _Bundle(older)]);
      final service = _FakeTranscriptionService();
      final runner = PendingReviewRunner(reader: reader, service: service);
      addTearDown(runner.dispose);

      await runner.runPending(
          since: DateTime.utc(2100, 1, 2, 0, 1).toLocal());

      expect(service.calls, [newest]);
    });

    test('`since` null keeps every provisional bundle (the whole store)',
        () async {
      final reader = _FakeNuiReader(const [
        _Bundle(newest),
        _Bundle(older, provisional: false),
        _Bundle(ancient),
      ]);
      final service = _FakeTranscriptionService();
      final runner = PendingReviewRunner(reader: reader, service: service);
      addTearDown(runner.dispose);

      await runner.runPending();

      expect(service.calls, [newest, ancient]);
    });

    test('a name carrying no parseable stamp is skipped under `since` and '
        'kept without one', () async {
      final bundles = const [_Bundle(newest), _Bundle('not-a-bundle-name')];

      final bounded = _FakeNuiReader(bundles);
      final boundedService = _FakeTranscriptionService();
      final boundedRunner =
          PendingReviewRunner(reader: bounded, service: boundedService);
      addTearDown(boundedRunner.dispose);
      await boundedRunner.runPending(since: DateTime.utc(2100, 1, 2));
      expect(boundedService.calls, [newest],
          reason: 'a bundle that cannot prove it belongs to the session is '
              'left for the on-open path');

      final all = _FakeNuiReader(bundles);
      final allService = _FakeTranscriptionService();
      final allRunner = PendingReviewRunner(reader: all, service: allService);
      addTearDown(allRunner.dispose);
      await allRunner.runPending();
      expect(allService.calls, [newest, 'not-a-bundle-name']);
    });

    test('a session that wrote nothing runs no pass at all', () async {
      final reader = _FakeNuiReader(const [_Bundle(ancient)]);
      final service = _FakeTranscriptionService();
      final runner = PendingReviewRunner(reader: reader, service: service);
      addTearDown(runner.dispose);

      await runner.runPending(since: DateTime.utc(2100, 1, 2, 0, 1));

      expect(service.calls, isEmpty);
      expect(runner.progress.value, ReviewProgress.idle);
    });

  group('unreliable cycles', () {
    RecordedCycleRef ref(String stamp,
            {String outcome = SessionRecorder.outcomeTranscriptUnreliable}) =>
        RecordedCycleRef(
          sessionName: '20260115T190000Z',
          cycleName: '$stamp-$outcome',
          stamp: stamp,
          outcome: outcome,
          dirPath: '/c/$stamp-$outcome',
        );

    Future<RecordedCycle> read(RecordedCycleRef r, {String? review}) async =>
        RecordedCycle(
          ref: r,
          windowStart: r.windowEndFromName,
          windowEnd: r.windowEndFromName,
          outcome: r.outcome,
          detectedSpeech: null,
          gateReason: null,
          difficulty: null,
          transcript: '',
          reviewTranscript: review,
          audioPath: '${r.dirPath}/audio.wav',
          audioFormat: EncodeResult.formatWav,
        );

    final since = DateTime.utc(2026, 1, 15, 19, 0, 0);
    final oldest = ref('20260115T185900Z');
    final first = ref('20260115T190130Z');
    final second = ref('20260115T190230Z');
    final reviewed = ref('20260115T190330Z');
    final clean = ref('20260115T190430Z',
        outcome: SessionRecorder.outcomeClean);

    PendingReviewRunner build(_FakeTranscriptionService service,
        {_FakeNuiReader? reader, List<String>? logs}) {
      final runner = PendingReviewRunner(
        reader: reader ?? _FakeNuiReader(const []),
        service: service,
        log: logs?.add,
        cycleLister: () async => [oldest, first, second, reviewed, clean],
        cycleReader: (r) => read(r, review: r == reviewed ? 'done' : null),
      );
      addTearDown(runner.dispose);
      return runner;
    }

    test(
        'in-session unreliable cycles without a review transcript run, '
        'newest first, after the bundles', () async {
      final service = _FakeTranscriptionService();
      final runner = build(service,
          reader: _FakeNuiReader(const [_Bundle('20260115T190100Z-x')]));
      final totals = <int>[];
      runner.progress.addListener(() => totals.add(runner.progress.value.total));

      await runner.runPending(since: since);

      expect(service.calls, ['20260115T190100Z-x']);
      expect(service.cycleCalls, [second.dirPath, first.dirPath],
          reason: 'older, reviewed and non-unreliable cycles are skipped');
      expect(totals.where((t) => t > 0).toSet(), {3}, reason: 'cycles count into the total');
      expect(runner.progress.value, ReviewProgress.idle);

    });

    test('a failing cycle is skipped and the rest still run', () async {
      final service =
          _FakeTranscriptionService(cycleThrowFor: {second.dirPath});
      final logs = <String>[];
      final runner = build(service, logs: logs);

      await runner.runPending(since: since);

      expect(service.cycleCalls, [second.dirPath, first.dirPath]);
      expect(logs, isNotEmpty);
      expect(runner.progress.value, ReviewProgress.idle);
    });

    test('an unbounded pass leaves cycles alone', () async {
      final service = _FakeTranscriptionService();
      final runner = build(service);

      await runner.runPending();

      expect(service.cycleCalls, isEmpty);
    });
  });
  });
}
