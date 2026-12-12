import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:conversationfit/features/audio_capture/audio_buffer.dart';
import 'package:conversationfit/features/nuis/session_recorder.dart';
import 'package:conversationfit/features/nuis/snippet_encoder.dart';

/// Writes a byte-counted stub instead of encoding, so the recorder's file
/// layout is testable without the platform AAC channel (same seam the NUI
/// writer's tests use).
class _StubEncoder implements SnippetEncoder {
  int calls = 0;
  final int bytes;

  _StubEncoder({this.bytes = 64});

  /// Named so the byte count the summary test asserts against is stated once,
  /// here, rather than repeated as a literal at the assertion.
  static const int defaultBytes = 64;

  @override
  Future<EncodeResult> encodeToFile({
    required List<int> samples,
    required int sampleRateHz,
    required String outPathWithoutExtension,
  }) async {
    calls++;
    final path = '$outPathWithoutExtension.m4a';
    await File(path).writeAsBytes(List<int>.filled(bytes, 0), flush: true);
    return EncodeResult(path: path, format: EncodeResult.formatAac);
  }
}

/// An encoder that always fails, for the "a recording failure never reaches
/// the cycle" invariant.
class _ThrowingEncoder implements SnippetEncoder {
  @override
  Future<EncodeResult> encodeToFile({
    required List<int> samples,
    required int sampleRateHz,
    required String outPathWithoutExtension,
  }) async =>
      throw StateError('no encoder here');
}

AudioSnippet _snippet(DateTime capturedAt, {int samples = 1600}) => AudioSnippet(
      samples: List<int>.filled(samples, 7),
      sampleRateHz: 16000,
      capturedAt: capturedAt,
    );

void main() {
  late Directory tmp;
  late _StubEncoder encoder;
  late SessionRecorder recorder;

  final sessionStart = DateTime.utc(2026, 1, 15, 19, 0, 0);

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('session_recorder_test');
    encoder = _StubEncoder(bytes: _StubEncoder.defaultBytes);
    recorder = SessionRecorder(
      supportDirResolver: () async => tmp,
      encoder: encoder,
      maxSessions: 3,
    );
  });

  tearDown(() {
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  Directory sessionsRoot() =>
      Directory('${tmp.path}/${SessionRecorder.sessionsDirName}');

  List<String> cycleDirs(String sessionName) => Directory(
              '${sessionsRoot().path}/$sessionName')
          .listSync()
          .whereType<Directory>()
          .map((d) => d.path.split('/').last)
          .toList()
        ..sort();

  test('beginSession creates a UTC-named session directory', () async {
    await recorder.beginSession(sessionStart);
    expect(Directory('${sessionsRoot().path}/20260115T190000Z').existsSync(),
        isTrue);
  });

  test('one recorded cycle writes audio, transcript and snapshot', () async {
    await recorder.beginSession(sessionStart);
    await recorder.recordCycle(
      snippet: _snippet(DateTime.utc(2026, 1, 15, 19, 0, 30)),
      windowStart: DateTime.utc(2026, 1, 15, 19, 0, 0),
      windowEnd: DateTime.utc(2026, 1, 15, 19, 0, 30),
      outcome: SessionRecorder.outcomeClean,
      rawTranscript: 'guten abend zusammen',
    );
    await recorder.drain();

    expect(cycleDirs('20260115T190000Z'), ['20260115T190030Z-clean']);
    final dir =
        '${sessionsRoot().path}/20260115T190000Z/20260115T190030Z-clean';
    expect(File('$dir/audio.m4a').existsSync(), isTrue);
    expect(File('$dir/transcript.txt').readAsStringSync(),
        'guten abend zusammen');
    expect(File('$dir/snapshot.json').existsSync(), isTrue);
    expect(encoder.calls, 1);
  });

  test('the snapshot carries the decision fields a host review needs',
      () async {
    await recorder.beginSession(sessionStart);
    await recorder.recordCycle(
      snippet: _snippet(DateTime.utc(2026, 1, 15, 19, 1, 30)),
      windowStart: DateTime.utc(2026, 1, 15, 19, 0, 30),
      windowEnd: DateTime.utc(2026, 1, 15, 19, 1, 30),
      outcome: SessionRecorder.outcomeFired,
      detectedSpeech: const Duration(milliseconds: 4200),
      gateReason: null,
      rawTranscript: 'was hast du gesagt bitte',
      decision: const {'source': 'llm', 'latency_ms': 5656},
      rmsDbfs: -33.0,
      difficulty: true,
    );
    await recorder.drain();

    final json = jsonDecode(File(
            '${sessionsRoot().path}/20260115T190000Z/'
            '20260115T190130Z-fired/snapshot.json')
        .readAsStringSync()) as Map<String, dynamic>;

    expect(json['schema_version'], 1);
    expect(json['window_start'], '2026-01-15T19:00:30.000Z');
    expect(json['window_end'], '2026-01-15T19:01:30.000Z');
    expect(json['speech_ms'], 4200);
    expect(json['outcome'], 'fired');
    expect(json['gate_reason'], isNull);
    expect(json['decision'], {'source': 'llm', 'latency_ms': 5656});
    expect(json.containsKey('env_label'), isFalse);
    expect(json.containsKey('env_source'), isFalse);
    expect(json['rms_dbfs'], -33.0);
    expect(json['difficulty'], isTrue);
    expect(json['words'], 5);
    expect(json['final'], isFalse);
  });

  test('the cycle judged at stop is marked final in its snapshot', () async {
    await recorder.beginSession(sessionStart);
    await recorder.recordCycle(
      snippet: _snippet(DateTime.utc(2026, 1, 15, 19, 2, 0)),
      windowStart: DateTime.utc(2026, 1, 15, 19, 1, 30),
      windowEnd: DateTime.utc(2026, 1, 15, 19, 2, 0),
      outcome: SessionRecorder.outcomeClean,
      isFinal: true,
    );
    await recorder.drain();

    final json = jsonDecode(File('${sessionsRoot().path}/20260115T190000Z/'
            '20260115T190200Z-clean/snapshot.json')
        .readAsStringSync()) as Map<String, dynamic>;
    expect(json['final'], isTrue);
  });

  // The cycle names its microphone and reads it
  // back.
  test('the snapshot carries the mic and the cycle reads it back', () async {
    await recorder.beginSession(sessionStart);
    await recorder.recordCycle(
      snippet: _snippet(DateTime.utc(2026, 1, 15, 19, 2, 0)),
      windowStart: DateTime.utc(2026, 1, 15, 19, 1, 30),
      windowEnd: DateTime.utc(2026, 1, 15, 19, 2, 0),
      outcome: SessionRecorder.outcomeClean,
      mic: 'hearing aid (Phonak)',
    );
    await recorder.drain();

    final json = jsonDecode(File('${sessionsRoot().path}/20260115T190000Z/'
            '20260115T190200Z-clean/snapshot.json')
        .readAsStringSync()) as Map<String, dynamic>;
    expect(json['mic'], 'hearing aid (Phonak)');
    final ref = (await recorder.indexCycles())['20260115T190200Z']!;
    expect((await RecordedCycle.read(ref)).mic, 'hearing aid (Phonak)');
  });

  test('the snapshot carries the live stt time and model, read back',
      () async {
    await recorder.beginSession(sessionStart);
    await recorder.recordCycle(
      snippet: _snippet(DateTime.utc(2026, 1, 15, 19, 2, 0)),
      windowStart: DateTime.utc(2026, 1, 15, 19, 1, 30),
      windowEnd: DateTime.utc(2026, 1, 15, 19, 2, 0),
      outcome: SessionRecorder.outcomeClean,
      sttMs: 10700,
      sttModel: 'base',
    );
    await recorder.drain();
    final ref = (await recorder.indexCycles())['20260115T190200Z']!;
    final cycle = await RecordedCycle.read(ref);
    expect(cycle.liveSttMs, 10700);
    expect(cycle.liveModel, 'base');
  });

  test('a cycle without stt_ms reads back with no live time', () async {
    await recorder.beginSession(sessionStart);
    await recorder.recordCycle(
      snippet: _snippet(DateTime.utc(2026, 1, 15, 19, 2, 0)),
      windowStart: DateTime.utc(2026, 1, 15, 19, 1, 30),
      windowEnd: DateTime.utc(2026, 1, 15, 19, 2, 0),
      outcome: SessionRecorder.outcomeClean,
    );
    await recorder.drain();
    final ref = (await recorder.indexCycles())['20260115T190200Z']!;
    final cycle = await RecordedCycle.read(ref);
    expect(cycle.liveSttMs, isNull);
    expect(cycle.liveModel, isNull);
  });

  group('review and Turbo transcripts of a cycle', () {
    Future<RecordedCycleRef> stored() async {
      await recorder.beginSession(sessionStart);
      await recorder.recordCycle(
        snippet: _snippet(DateTime.utc(2026, 1, 15, 19, 2, 0)),
        windowStart: DateTime.utc(2026, 1, 15, 19, 1, 30),
        windowEnd: DateTime.utc(2026, 1, 15, 19, 2, 0),
        outcome: SessionRecorder.outcomeClean,
      );
      await recorder.drain();
      return (await recorder.indexCycles())['20260115T190200Z']!;
    }

    test('both files are exposed with their model and time', () async {
      final ref = await stored();
      File('${ref.dirPath}/review_transcript.txt').writeAsStringSync(
          '# transcribed from audio: small-q5_1 x decode_ms=37200\nsmall text\n');
      File('${ref.dirPath}/transcript_turbo.txt').writeAsStringSync(
          '# transcribed from audio: large-v3-turbo-q5_0 x decode_ms=286500\n'
          'turbo text\n');
      final cycle = await RecordedCycle.read(ref);
      expect(cycle.reviewTranscript, 'small text');
      expect(cycle.reviewModel, 'small-q5_1');
      expect(cycle.reviewDecodeMs, 37200);
      expect(cycle.turboTranscript, 'turbo text');
      expect(cycle.turboModel, 'large-v3-turbo-q5_0');
      expect(cycle.turboDecodeMs, 286500);
    });

    test('a review file holding a Turbo run reads as the Turbo one', () async {
      final ref = await stored();
      File('${ref.dirPath}/review_transcript.txt').writeAsStringSync(
          '# transcribed from audio: large-v3-turbo-q5_0 x\nold turbo\n');
      final cycle = await RecordedCycle.read(ref);
      expect(cycle.reviewTranscript, isNull);
      expect(cycle.turboTranscript, 'old turbo');
      expect(cycle.turboModel, 'large-v3-turbo-q5_0');
      expect(cycle.turboDecodeMs, isNull);
    });
  });

  test('a gated cycle records an empty transcript and its gate reason',
      () async {
    await recorder.beginSession(sessionStart);
    await recorder.recordCycle(
      snippet: _snippet(DateTime.utc(2026, 1, 15, 19, 2, 0)),
      windowStart: DateTime.utc(2026, 1, 15, 19, 1, 30),
      windowEnd: DateTime.utc(2026, 1, 15, 19, 2, 0),
      outcome: SessionRecorder.outcomeSpeechGated,
      detectedSpeech: const Duration(milliseconds: 300),
      gateReason: 'speech_gated',
    );
    await recorder.drain();

    final dir = '${sessionsRoot().path}/20260115T190000Z/'
        '20260115T190200Z-speech_gated';
    expect(File('$dir/transcript.txt').existsSync(), isTrue);
    expect(File('$dir/transcript.txt').readAsStringSync(), isEmpty);

    final json = jsonDecode(File('$dir/snapshot.json').readAsStringSync())
        as Map<String, dynamic>;
    expect(json['gate_reason'], 'speech_gated');
    expect(json['words'], 0);
    expect(json['decision'], isNull);
  });

  test('two cycles in one session both land, named by window end', () async {
    await recorder.beginSession(sessionStart);
    for (final second in [30, 60]) {
      final end = sessionStart.add(Duration(seconds: second));
      await recorder.recordCycle(
        snippet: _snippet(end),
        windowStart: end.subtract(const Duration(seconds: 30)),
        windowEnd: end,
        outcome: SessionRecorder.outcomeClean,
      );
    }
    await recorder.drain();

    expect(cycleDirs('20260115T190000Z'),
        ['20260115T190030Z-clean', '20260115T190100Z-clean']);
  });

  test('retention deletes the oldest session beyond the cap', () async {
    for (var i = 0; i < 4; i++) {
      await recorder.beginSession(sessionStart.add(Duration(hours: i)));
      await recorder.drain();
    }

    final kept = sessionsRoot()
        .listSync()
        .whereType<Directory>()
        .map((d) => d.path.split('/').last)
        .toList()
      ..sort();
    expect(kept.length, 3);
    expect(kept.contains('20260115T190000Z'), isFalse,
        reason: 'the oldest session is the one pruned');
    expect(kept, [
      '20260115T200000Z',
      '20260115T210000Z',
      '20260115T220000Z',
    ]);
  });

  test('an encoder failure never throws and writes no cycle directory',
      () async {
    final failing = SessionRecorder(
      supportDirResolver: () async => tmp,
      encoder: _ThrowingEncoder(),
      maxSessions: 3,
    );
    await failing.beginSession(sessionStart);
    await failing.recordCycle(
      snippet: _snippet(DateTime.utc(2026, 1, 15, 19, 0, 30)),
      windowStart: DateTime.utc(2026, 1, 15, 19, 0, 0),
      windowEnd: DateTime.utc(2026, 1, 15, 19, 0, 30),
      outcome: SessionRecorder.outcomeClean,
    );
    await failing.drain();

    expect(cycleDirs('20260115T190000Z'), isEmpty);
    expect(Directory('${tmp.path}/${SessionRecorder.tmpDirName}').existsSync(),
        isFalse,
        reason: 'a failed write leaves no temp tree behind');
  });

  test('recordCycle before any beginSession is a no-op, not a throw', () async {
    await recorder.recordCycle(
      snippet: _snippet(DateTime.utc(2026, 1, 15, 19, 0, 30)),
      windowStart: DateTime.utc(2026, 1, 15, 19, 0, 0),
      windowEnd: DateTime.utc(2026, 1, 15, 19, 0, 30),
      outcome: SessionRecorder.outcomeClean,
    );
    await recorder.drain();
    expect(sessionsRoot().existsSync(), isFalse);
  });

  test('summary reports the session count and the bytes on disk', () async {
    expect((await recorder.summary()).sessionCount, 0);
    expect((await recorder.summary()).bytes, 0);

    await recorder.beginSession(sessionStart);
    await recorder.recordCycle(
      snippet: _snippet(DateTime.utc(2026, 1, 15, 19, 0, 30)),
      windowStart: DateTime.utc(2026, 1, 15, 19, 0, 0),
      windowEnd: DateTime.utc(2026, 1, 15, 19, 0, 30),
      outcome: SessionRecorder.outcomeClean,
      rawTranscript: 'hallo',
    );
    await recorder.drain();

    final summary = await recorder.summary();
    expect(summary.sessionCount, 1);
    // Stub audio bytes + 5 transcript bytes + a non-empty snapshot.
    expect(summary.bytes, greaterThan(_StubEncoder.defaultBytes + 5));
  });

  test('deleteAll empties the tree', () async {
    await recorder.beginSession(sessionStart);
    await recorder.recordCycle(
      snippet: _snippet(DateTime.utc(2026, 1, 15, 19, 0, 30)),
      windowStart: DateTime.utc(2026, 1, 15, 19, 0, 0),
      windowEnd: DateTime.utc(2026, 1, 15, 19, 0, 30),
      outcome: SessionRecorder.outcomeClean,
    );
    await recorder.drain();
    expect((await recorder.summary()).sessionCount, 1);

    await recorder.deleteAll();
    expect((await recorder.summary()).sessionCount, 0);
    expect((await recorder.summary()).bytes, 0);
  });

  // "Delete all data" must hear a failed delete.
  test('a failed deleteAll reaches the caller and the queue goes on',
      () async {
    var fail = true;
    final failing = SessionRecorder(
      supportDirResolver: () async =>
          fail ? throw const FileSystemException('denied') : tmp,
      encoder: encoder,
      maxSessions: 3,
    );
    await expectLater(
        failing.deleteAll(), throwsA(isA<FileSystemException>()));
    fail = false;
    await failing.deleteAll();
    await failing.drain();
  });

  test('deleteAll on an empty tree is a no-op', () async {
    await recorder.deleteAll();
    expect((await recorder.summary()).sessionCount, 0);
  });

  group('cycle audio cleanup',
      () {
    Future<void> record(DateTime end) => recorder.recordCycle(
          snippet: _snippet(end),
          windowStart: end.subtract(const Duration(seconds: 30)),
          windowEnd: end,
          outcome: SessionRecorder.outcomeClean,
        );

    test('the max age is 360 minutes', () {
      expect(SessionRecorder.cycleAudioMaxAge, const Duration(minutes: 360));
    });

    test('deleteCycles removes the listed cycles and an emptied session',
        () async {
      await recorder.beginSession(sessionStart);
      await record(sessionStart.add(const Duration(seconds: 30)));
      await record(sessionStart.add(const Duration(seconds: 60)));
      await recorder.drain();
      final refs = (await recorder.indexCycles()).bySession.values.single;

      expect(await recorder.deleteCycles([refs.first]), 1);
      expect((await recorder.indexCycles()).byStamp, hasLength(1));
      expect(await recorder.deleteCycles([refs.last]), 1);
      expect((await recorder.indexCycles()).isEmpty, isTrue);
      expect(Directory('${tmp.path}/sessions/20260115T190000Z').existsSync(),
          isFalse);
    });

    test('deleteCyclesOlderThan removes only cycles past the max age',
        () async {
      await recorder.beginSession(sessionStart);
      await record(sessionStart.add(const Duration(seconds: 30)));
      await record(sessionStart.add(const Duration(hours: 7)));
      await recorder.drain();

      final removed = await recorder.deleteCyclesOlderThan(
          now: sessionStart.add(const Duration(hours: 7, minutes: 1)));

      expect(removed, 1);
      expect((await recorder.indexCycles()).byStamp.keys,
          ['20260116T020000Z']);
    });
  });

  group('indexCycles', () {
    test('returns an empty index when nothing was ever recorded', () async {
      final index = await recorder.indexCycles();
      expect(index.isEmpty, isTrue);
      expect(index.bySession, isEmpty);
    });

    test('keys every stored cycle by its window-end stamp', () async {
      await recorder.beginSession(sessionStart);
      for (final second in [30, 60]) {
        final end = sessionStart.add(Duration(seconds: second));
        await recorder.recordCycle(
          snippet: _snippet(end),
          windowStart: end.subtract(const Duration(seconds: 30)),
          windowEnd: end,
          outcome: second == 30
              ? SessionRecorder.outcomeClean
              : SessionRecorder.outcomeFired,
        );
      }
      await recorder.drain();

      final index = await recorder.indexCycles();
      expect(index.byStamp.keys.toList()..sort(),
          ['20260115T190030Z', '20260115T190100Z']);
      final fired = index['20260115T190100Z']!;
      expect(fired.outcome, SessionRecorder.outcomeFired);
      expect(fired.sessionName, '20260115T190000Z');
      expect(fired.cycleName, '20260115T190100Z-fired');
      expect(Directory(fired.dirPath).existsSync(), isTrue);
    });

    test('spans every retained session', () async {
      for (final hour in [0, 1]) {
        final start = sessionStart.add(Duration(hours: hour));
        await recorder.beginSession(start);
        final end = start.add(const Duration(seconds: 30));
        await recorder.recordCycle(
          snippet: _snippet(end),
          windowStart: start,
          windowEnd: end,
          outcome: SessionRecorder.outcomeClean,
        );
      }
      await recorder.drain();

      final index = await recorder.indexCycles();
      expect(index.byStamp.keys.toList()..sort(),
          ['20260115T190030Z', '20260115T200030Z']);
      expect(index.bySession.keys.toList()..sort(),
          ['20260115T190000Z', '20260115T200000Z']);
    });

    test('ignores foreign entries in the tree', () async {
      await recorder.beginSession(sessionStart);
      await recorder.drain();
      File('${sessionsRoot().path}/README.txt').writeAsStringSync('x');
      Directory('${sessionsRoot().path}/20260115T190000Z/notes')
          .createSync(recursive: true);

      expect((await recorder.indexCycles()).isEmpty, isTrue);
    });

    test('the newest session wins a stamp two sessions share', () async {
      final end = DateTime.utc(2026, 1, 15, 19, 0, 30);
      for (final hour in [0, 1]) {
        await recorder.beginSession(sessionStart.add(Duration(hours: hour)));
        await recorder.recordCycle(
          snippet: _snippet(end),
          windowStart: end.subtract(const Duration(seconds: 30)),
          windowEnd: end,
          outcome: hour == 0
              ? SessionRecorder.outcomeClean
              : SessionRecorder.outcomeDifficult,
        );
      }
      await recorder.drain();

      final index = await recorder.indexCycles();
      expect(index.byStamp, hasLength(1));
      expect(index['20260115T190030Z']!.sessionName, '20260115T200000Z',
          reason: 'the newer recording is the one a reviewer wants');
      expect(index['20260115T190030Z']!.outcome,
          SessionRecorder.outcomeDifficult);
    });
  });

  group('RecordedCycle.read', () {
    test('reads the window, the verdict fields and the transcript', () async {
      await recorder.beginSession(sessionStart);
      await recorder.recordCycle(
        snippet: _snippet(DateTime.utc(2026, 1, 15, 19, 1, 30)),
        windowStart: DateTime.utc(2026, 1, 15, 19, 0, 30),
        windowEnd: DateTime.utc(2026, 1, 15, 19, 1, 30),
        outcome: SessionRecorder.outcomeClean,
        detectedSpeech: const Duration(milliseconds: 4200),
        rawTranscript: 'guten abend zusammen',
        rmsDbfs: -30.0,
        difficulty: false,
      );
      await recorder.drain();

      final ref = (await recorder.indexCycles())['20260115T190130Z']!;
      final cycle = await RecordedCycle.read(ref);

      expect(cycle.windowStart, DateTime.utc(2026, 1, 15, 19, 0, 30));
      expect(cycle.windowEnd, DateTime.utc(2026, 1, 15, 19, 1, 30));
      expect(cycle.windowLength, const Duration(seconds: 60));
      expect(cycle.outcome, SessionRecorder.outcomeClean);
      expect(cycle.detectedSpeech, const Duration(milliseconds: 4200));
      expect(cycle.gateReason, isNull);
      expect(cycle.rmsDbfs, -30.0);
      expect(cycle.difficulty, isFalse);
      expect(cycle.transcript, 'guten abend zusammen');
      expect(cycle.audioPath, '${ref.dirPath}/audio.m4a');
      expect(cycle.audioFormat, EncodeResult.formatAac);
    });

    test('a gated cycle reads back with its gate reason and no transcript',
        () async {
      await recorder.beginSession(sessionStart);
      await recorder.recordCycle(
        snippet: _snippet(DateTime.utc(2026, 1, 15, 19, 2, 0)),
        windowStart: DateTime.utc(2026, 1, 15, 19, 1, 30),
        windowEnd: DateTime.utc(2026, 1, 15, 19, 2, 0),
        outcome: SessionRecorder.outcomeSpeechGated,
        detectedSpeech: const Duration(milliseconds: 300),
        gateReason: 'speech_gated',
      );
      await recorder.drain();

      final ref = (await recorder.indexCycles())['20260115T190200Z']!;
      final cycle = await RecordedCycle.read(ref);

      expect(cycle.gateReason, 'speech_gated');
      expect(cycle.transcript, isEmpty);
      expect(cycle.rmsDbfs, isNull);
    });

    test('an unreadable snapshot still yields a playable cycle', () async {
      await recorder.beginSession(sessionStart);
      await recorder.recordCycle(
        snippet: _snippet(DateTime.utc(2026, 1, 15, 19, 0, 30)),
        windowStart: DateTime.utc(2026, 1, 15, 19, 0, 0),
        windowEnd: DateTime.utc(2026, 1, 15, 19, 0, 30),
        outcome: SessionRecorder.outcomeClean,
        rawTranscript: 'hallo',
      );
      await recorder.drain();
      final ref = (await recorder.indexCycles())['20260115T190030Z']!;
      File('${ref.dirPath}/snapshot.json').writeAsStringSync('{ not json');

      final cycle = await RecordedCycle.read(ref);
      expect(cycle.windowEnd, DateTime.utc(2026, 1, 15, 19, 0, 30),
          reason: 'the directory name still states the window end');
      expect(cycle.transcript, 'hallo');
      expect(cycle.audioPath, '${ref.dirPath}/audio.m4a');
    });
  });

  group('index neighbours', () {
    /// Three cycles in one session, ending at :30, :60 and :90.
    Future<void> recordThree() async {
      await recorder.beginSession(sessionStart);
      for (final second in [30, 60, 90]) {
        final end = sessionStart.add(Duration(seconds: second));
        await recorder.recordCycle(
          snippet: _snippet(end),
          windowStart: end.subtract(const Duration(seconds: 30)),
          windowEnd: end,
          outcome: SessionRecorder.outcomeClean,
        );
      }
      await recorder.drain();
    }

    test('a middle cycle has both neighbours, in window order', () async {
      await recordThree();
      final index = await recorder.indexCycles();
      final middle = index['20260115T190100Z']!;

      expect(index.previousOf(middle)!.stamp, '20260115T190030Z');
      expect(index.nextOf(middle)!.stamp, '20260115T190130Z');
    });

    test('the ends of a session have no neighbour beyond them', () async {
      await recordThree();
      final index = await recorder.indexCycles();

      expect(index.previousOf(index['20260115T190030Z']!), isNull);
      expect(index.nextOf(index['20260115T190130Z']!), isNull);
    });

    test('neighbours never cross a session boundary', () async {
      await recordThree();
      // A second session whose first cycle is later than session one's last.
      final laterStart = sessionStart.add(const Duration(hours: 1));
      await recorder.beginSession(laterStart);
      final laterEnd = laterStart.add(const Duration(seconds: 30));
      await recorder.recordCycle(
        snippet: _snippet(laterEnd),
        windowStart: laterStart,
        windowEnd: laterEnd,
        outcome: SessionRecorder.outcomeClean,
      );
      await recorder.drain();

      final index = await recorder.indexCycles();
      expect(index.nextOf(index['20260115T190130Z']!), isNull,
          reason: 'the next session is a different recording, not the next '
              'cycle');
      expect(index.previousOf(index['20260115T200030Z']!), isNull);
    });

    test('a session lists its cycles in window order', () async {
      await recordThree();
      final index = await recorder.indexCycles();

      expect(
          index.bySession['20260115T190000Z']!.map((c) => c.stamp).toList(), [
        '20260115T190030Z',
        '20260115T190100Z',
        '20260115T190130Z',
      ]);
    });

    test('a ref the index does not hold has no neighbours', () async {
      await recordThree();
      final index = await recorder.indexCycles();
      const foreign = RecordedCycleRef(
        sessionName: '20990101T000000Z',
        cycleName: '20990101T000030Z-clean',
        stamp: '20990101T000030Z',
        outcome: SessionRecorder.outcomeClean,
        dirPath: '/nowhere',
      );

      expect(index.previousOf(foreign), isNull);
      expect(index.nextOf(foreign), isNull);
    });

    test('lookup by cycle name finds the exact cycle of a session', () async {
      await recordThree();
      final index = await recorder.indexCycles();

      final found = index.bySessionAndCycle(
          '20260115T190000Z', '20260115T190100Z-clean');
      expect(found!.stamp, '20260115T190100Z');
      expect(index.bySessionAndCycle('20260115T190000Z', 'nope'), isNull);
      expect(index.bySessionAndCycle('nope', '20260115T190100Z-clean'),
          isNull);
    });
  });
}
