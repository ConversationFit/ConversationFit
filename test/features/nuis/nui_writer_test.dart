import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conversationfit/features/audio_capture/ring_buffer.dart';
import 'package:conversationfit/features/nuis/nui_writer.dart';
import 'package:conversationfit/features/nuis/snippet_encoder.dart';
import 'package:conversationfit/features/nuis/transcript_log.dart';
import 'package:flutter_test/flutter_test.dart';

/// Stub [SnippetEncoder]: writes a marker file at the requested path (the
/// contract format) and reports whichever format is configured. Set
/// [shouldThrow] to exercise the mid-write failure path.
class _StubEncoder implements SnippetEncoder {
  bool shouldThrow = false;
  String format = EncodeResult.formatAac;

  @override
  Future<EncodeResult> encodeToFile({
    required List<int> samples,
    required int sampleRateHz,
    required String outPathWithoutExtension,
  }) async {
    if (shouldThrow) throw Exception('encoder boom');
    final ext = format == EncodeResult.formatAac ? '.m4a' : '.wav';
    final path = '$outPathWithoutExtension$ext';
    await File(path).writeAsString('marker');
    return EncodeResult(path: path, format: format);
  }
}

/// Stub [SnippetEncoder] whose `encodeToFile` parks on an externally-held
/// [Completer] before writing its marker file — lets a test hold a
/// [NuiWriter.capture] call mid-assembly (past `tmpBundleDir.create`,
/// before the audio file exists) so it can exercise what runs concurrently
/// with it.
class _GatedEncoder implements SnippetEncoder {
  final Completer<void> gate;
  String format = EncodeResult.formatAac;

  _GatedEncoder(this.gate);

  @override
  Future<EncodeResult> encodeToFile({
    required List<int> samples,
    required int sampleRateHz,
    required String outPathWithoutExtension,
  }) async {
    await gate.future;
    final ext = format == EncodeResult.formatAac ? '.m4a' : '.wav';
    final path = '$outPathWithoutExtension$ext';
    await File(path).writeAsString('marker');
    return EncodeResult(path: path, format: format);
  }
}

SpanRead _span({
  Duration requestedOffset = Duration.zero,
  Duration requestedLength = const Duration(seconds: 120),
  Duration coveredOffset = Duration.zero,
  Duration coveredLength = const Duration(seconds: 40),
  bool clamped = true,
}) =>
    SpanRead(
      samples: List<int>.generate(10, (i) => i),
      sampleRateHz: 16000,
      requestedOffset: requestedOffset,
      requestedLength: requestedLength,
      coveredOffset: coveredOffset,
      coveredLength: coveredLength,
      clamped: clamped,
    );

void main() {
  late Directory tmp;
  late _StubEncoder stub;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('NUI_writer_test');
    stub = _StubEncoder();
  });

  tearDown(() {
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  /// No clock seam any more: a bundle's directory timestamp comes from the
  /// `pointOfTime` its own `capture()` call passes, so every test below pins
  /// the name with the instant it already has to pass.
  NuiWriter buildWriter() => NuiWriter(
        supportDirResolver: () async => tmp,
        encoder: stub,
      );

  group('bundle directory naming', () {
    test('name matches the known-clock-instant example', () async {
      final writer = buildWriter();
      final pointOfTime = DateTime.utc(2100, 1, 2, 6, 30, 45);

      final result = await writer.capture(
        trigger: NuiTrigger.autodetected,
        span: _span(),
        pointOfTime: pointOfTime,
        transcriptLines: const [],
        difficulty: true,
        snrSeries: const [
          [1, 2, 3, 4, 5, 6, 7, 8]
        ],
      );

      expect(result.bundleName, '21000102T063045Z-autodetected');
      expect(
        Directory('${tmp.path}/incidents/21000102T063045Z-autodetected')
            .existsSync(),
        isTrue,
      );
      expect(result.bundleDirPath,
          '${tmp.path}/incidents/21000102T063045Z-autodetected');
    });

    test('manualflag trigger uses the manualflag suffix', () async {
      final writer = buildWriter();

      final result = await writer.capture(
        trigger: NuiTrigger.manualflag,
        span: _span(),
        pointOfTime: DateTime.utc(2100, 1, 2, 6, 30, 45),
        transcriptLines: const [],
        difficulty: true,
        snrSeries: const [],
      );

      expect(result.bundleName, '21000102T063045Z-manualflag');
    });

    test('same-second collision gets a -2 suffix ahead of the trigger suffix',
        () async {
      final writer = buildWriter();

      final first = await writer.capture(
        trigger: NuiTrigger.autodetected,
        span: _span(),
        pointOfTime: DateTime.utc(2100, 1, 2, 6, 30, 45),
        transcriptLines: const [],
        difficulty: true,
        snrSeries: const [],
      );
      final second = await writer.capture(
        trigger: NuiTrigger.autodetected,
        span: _span(),
        pointOfTime: DateTime.utc(2100, 1, 2, 6, 30, 45),
        transcriptLines: const [],
        difficulty: true,
        snrSeries: const [],
      );
      final third = await writer.capture(
        trigger: NuiTrigger.autodetected,
        span: _span(),
        pointOfTime: DateTime.utc(2100, 1, 2, 6, 30, 45),
        transcriptLines: const [],
        difficulty: true,
        snrSeries: const [],
      );

      expect(first.bundleName, '21000102T063045Z-autodetected');
      expect(second.bundleName, '21000102T063045Z-2-autodetected');
      expect(third.bundleName, '21000102T063045Z-3-autodetected');
    });
  });

  group('snapshot.json', () {
    test('contains every required field, including requested vs covered span',
        () async {
      final writer = buildWriter();
      stub.format = EncodeResult.formatWav;

      final result = await writer.capture(
        trigger: NuiTrigger.autodetected,
        span: _span(
          requestedOffset: Duration.zero,
          requestedLength: const Duration(seconds: 120),
          coveredOffset: Duration.zero,
          coveredLength: const Duration(seconds: 40),
          clamped: true,
        ),
        pointOfTime: DateTime.utc(2100, 1, 2, 6, 30, 45),
        transcriptLines: const [],
        rmsDbfs: -24.5,
        difficulty: true,
        snrSeries: const [
          [1, 2, 3, 4, 5, 6, 7, 8],
          [2, 3, 4, 5, 6, 7, 8, 9],
        ],
      );

      final snapshot = jsonDecode(
        File('${result.bundleDirPath}/snapshot.json').readAsStringSync(),
      ) as Map<String, dynamic>;

      expect(snapshot['schema_version'], 3);
      expect(snapshot['trigger'], 'autodetected');
      // No marked window was passed, so the key is absent entirely — the
      // same shape a pre-v2 bundle has.
      expect(snapshot.containsKey('marked_window'), isFalse);
      expect(snapshot['point_of_time'],
          DateTime.utc(2100, 1, 2, 6, 30, 45).toIso8601String());
      expect(snapshot.containsKey('env_label'), isFalse);
      expect(snapshot.containsKey('env_source'), isFalse);
      expect(snapshot['rms_dbfs'], -24.5);
      expect(snapshot['difficulty'], isTrue);
      expect(snapshot['audio_format'], EncodeResult.formatWav);
      // No mic passed: no key, read back as "Mic: not recorded".
      expect(snapshot.containsKey('mic'), isFalse);

      final span = snapshot['span'] as Map<String, dynamic>;
      expect(span['requested_offset_ms'], 0);
      expect(span['requested_length_ms'], 120000);
      expect(span['covered_offset_ms'], 0);
      expect(span['covered_length_ms'], 40000);
      expect(span['clamped'], isTrue);

      expect(
        snapshot['freq_summary_series_db'],
        [
          [1, 2, 3, 4, 5, 6, 7, 8],
          [2, 3, 4, 5, 6, 7, 8, 9],
        ],
      );
    });
  });

  // The bundle names its microphone.
  test('snapshot.json carries the mic in use', () async {
    final writer = buildWriter();
    final result = await writer.capture(
      trigger: NuiTrigger.autodetected,
      span: _span(),
      pointOfTime: DateTime.utc(2100, 1, 2, 6, 30, 45),
      transcriptLines: const [],
      difficulty: true,
      snrSeries: const [],
      mic: 'wired headset',
    );
    final snapshot = jsonDecode(
      File('${result.bundleDirPath}/snapshot.json').readAsStringSync(),
    ) as Map<String, dynamic>;
    expect(snapshot['mic'], 'wired headset');
  });

  group('marked_window', () {
    // With the shared `_span()` defaults (requestedOffset == coveredOffset ==
    // 0, coveredLength == 40 s), the bundle's audio covers exactly
    // [pointOfTime − 40 s, pointOfTime] — so an offset of N seconds into the
    // audio is `pointOfTime − (40 − N) s`.
    final pointOfTime = DateTime.utc(2100, 1, 2, 6, 30, 45);

    Future<Map<String, dynamic>> captureWith({
      DateTime? markedStart,
      DateTime? markedEnd,
      NuiTrigger trigger = NuiTrigger.autodetected,
    }) async {
      final writer = buildWriter();
      final result = await writer.capture(
        trigger: trigger,
        span: _span(),
        pointOfTime: pointOfTime,
        transcriptLines: const [],
        difficulty: true,
        snrSeries: const [],
        markedStart: markedStart,
        markedEnd: markedEnd,
      );
      return jsonDecode(
        File('${result.bundleDirPath}/snapshot.json').readAsStringSync(),
      ) as Map<String, dynamic>;
    }

    test('an auto-detection records the classified snippet as a suffix',
        () async {
      // The classified 30 s snippet ends where the audio ends → the last
      // 30 s of a 40 s recording, i.e. 10 s–40 s.
      final snapshot = await captureWith(
        markedStart: pointOfTime.subtract(const Duration(seconds: 30)),
        markedEnd: pointOfTime,
      );

      expect(snapshot['marked_window'],
          {'start_ms': 10000, 'end_ms': 40000});
    });

    test('a window running off the audio start is clipped, not dropped',
        () async {
      // Trigger soon after capture start: the classified snippet begins 10 s
      // BEFORE the (clamped) audio does. Only the overlap is recorded.
      final snapshot = await captureWith(
        markedStart: pointOfTime.subtract(const Duration(seconds: 50)),
        markedEnd: pointOfTime.subtract(const Duration(seconds: 20)),
      );

      expect(snapshot['marked_window'], {'start_ms': 0, 'end_ms': 20000});
    });

    test('a manual flag records a zero-length point at the audio end',
        () async {
      final snapshot = await captureWith(
        markedStart: pointOfTime,
        markedEnd: pointOfTime,
        trigger: NuiTrigger.manualflag,
      );

      expect(snapshot['marked_window'],
          {'start_ms': 40000, 'end_ms': 40000});
    });

    test('a window entirely outside the audio omits the key', () async {
      // Ten seconds AFTER the audio ends — nothing to point at, so the
      // bundle says nothing rather than pointing off the end of the file.
      final snapshot = await captureWith(
        markedStart: pointOfTime.add(const Duration(seconds: 5)),
        markedEnd: pointOfTime.add(const Duration(seconds: 10)),
      );

      expect(snapshot.containsKey('marked_window'), isFalse);
    });

    test('an inverted window omits the key', () async {
      final snapshot = await captureWith(
        markedStart: pointOfTime,
        markedEnd: pointOfTime.subtract(const Duration(seconds: 10)),
      );

      expect(snapshot.containsKey('marked_window'), isFalse);
    });

    test('a span clipped to zero length omits the key, a point does not', () {
      final coveredStart = DateTime.utc(2100, 1, 2, 6, 30, 0);
      const coveredLength = Duration(seconds: 40);

      // A span that only touches the audio's start edge contains none of it.
      expect(
        NuiWriter.markedWindowWithin(
          markedStart: coveredStart.subtract(const Duration(seconds: 30)),
          markedEnd: coveredStart,
          coveredStart: coveredStart,
          coveredLength: coveredLength,
        ),
        isNull,
      );

      // A point at that same edge is legitimately zero-length — it stays.
      expect(
        NuiWriter.markedWindowWithin(
          markedStart: coveredStart,
          markedEnd: coveredStart,
          coveredStart: coveredStart,
          coveredLength: coveredLength,
        ),
        const MarkedWindow(start: Duration.zero, end: Duration.zero),
      );
    });

    test('an unknown window (either bound omitted) yields no marker', () {
      final coveredStart = DateTime.utc(2100, 1, 2, 6, 30, 0);
      for (final (start, end) in [
        (null, coveredStart),
        (coveredStart, null),
        (null, null),
      ]) {
        expect(
          NuiWriter.markedWindowWithin(
            markedStart: start,
            markedEnd: end,
            coveredStart: coveredStart,
            coveredLength: const Duration(seconds: 40),
          ),
          isNull,
        );
      }
    });
  });

  // An auto bundle's audio no longer ends
  // at its point of time, because it carries the audio that followed the
  // judged window. The covered window is therefore anchored on the span's own
  // end, passed separately, while the point of time keeps naming the trigger.
  group('spanEndAt anchors the covered window', () {
    final pointOfTime = DateTime.utc(2100, 1, 15, 12, 0, 0);
    final spanEndAt = pointOfTime.add(const Duration(seconds: 75));

    test(
        'marked_window and transcript slicing follow the span end while '
        'point_of_time and the directory name stay at the trigger', () async {
      final writer = buildWriter();
      // 195 s of audio ending 75 s past the trigger: 60 s of pre-context,
      // the 60 s judged window, 75 s of post-trigger audio.
      final markedStart = pointOfTime.subtract(const Duration(seconds: 60));
      final coveredStart = spanEndAt.subtract(const Duration(seconds: 195));

      final result = await writer.capture(
        trigger: NuiTrigger.autodetected,
        span: _span(
          requestedLength: const Duration(seconds: 195),
          coveredLength: const Duration(seconds: 195),
          clamped: false,
        ),
        pointOfTime: pointOfTime,
        spanEndAt: spanEndAt,
        transcriptLines: [
          TranscriptLine(markedStart, pointOfTime, 'judged'),
          // A cycle 60 to 70 s AFTER the judged window: inside the bundle
          // only because the audio runs past the point of time.
          TranscriptLine(
            pointOfTime.add(const Duration(seconds: 60)),
            pointOfTime.add(const Duration(seconds: 70)),
            'after',
          ),
          // A cycle ending 10 s before the audio starts: still outside.
          TranscriptLine(
            coveredStart.subtract(const Duration(seconds: 20)),
            coveredStart.subtract(const Duration(seconds: 10)),
            'before',
          ),
        ],
        difficulty: true,
        snrSeries: const [],
        markedStart: markedStart,
        markedEnd: pointOfTime,
      );

      expect(result.bundleName, '21000115T120000Z-autodetected');
      final snapshot = jsonDecode(
        File('${result.bundleDirPath}/snapshot.json').readAsStringSync(),
      ) as Map<String, dynamic>;
      expect(snapshot['point_of_time'], pointOfTime.toIso8601String());
      final marked = snapshot['marked_window'] as Map<String, dynamic>;
      expect(marked['start_ms'], 60000);
      expect(marked['end_ms'], 120000);

      final text =
          File('${result.bundleDirPath}/transcript.txt').readAsStringSync();
      expect(text, contains('judged'));
      expect(text, contains('after'));
      expect(text, isNot(contains('before')));
    });

    test('omitting it is the same as passing the point of time', () async {
      Future<Map<String, dynamic>> captureWith(DateTime? spanEndAt) async {
        final writer = buildWriter();
        final result = await writer.capture(
          trigger: NuiTrigger.manualflag,
          span: _span(),
          pointOfTime: pointOfTime,
          spanEndAt: spanEndAt,
          transcriptLines: const [],
          difficulty: true,
          snrSeries: const [],
          markedStart: pointOfTime,
          markedEnd: pointOfTime,
        );
        final snapshot = jsonDecode(
          File('${result.bundleDirPath}/snapshot.json').readAsStringSync(),
        ) as Map<String, dynamic>;
        return snapshot['marked_window'] as Map<String, dynamic>;
      }

      // The manual-flag path passes none: its span still ends at the
      // confirmed position, so the point mark lands at the audio's end.
      expect(await captureWith(null), await captureWith(pointOfTime));
      expect((await captureWith(null))['start_ms'], 40000);
    });
  });

  group('transcript.txt', () {
    // Each line's audio window is [end − 10s, end] (the STT snippet window),
    // matching the engine's per-cycle stamping.
    TranscriptLine windowed(DateTime end, String text) =>
        TranscriptLine(end.subtract(const Duration(seconds: 10)), end, text);

    test(
        'provisional header + window-overlapping lines, stamped by window '
        'start and sorted', () async {
      final writer = buildWriter();
      final pointOfTime = DateTime.utc(2100, 1, 2, 6, 30, 45);
      // requestedOffset == coveredOffset == 0, coveredLength == 40s, so the
      // covered span is exactly [pointOfTime - 40s, pointOfTime].
      final coveredStart = pointOfTime.subtract(const Duration(seconds: 40));

      final lines = [
        // Entirely before the span (window ends before coveredStart).
        windowed(coveredStart.subtract(const Duration(seconds: 1)), 'too-early'),
        // Straddles coveredStart (window [coveredStart-7s, coveredStart+3s]) —
        // overlap semantics KEEP it even though it began before the span.
        windowed(coveredStart.add(const Duration(seconds: 3)), 'straddle-start'),
        windowed(coveredStart.add(const Duration(seconds: 25)), 'middle'),
        // Straddles coveredEnd (window [pointOfTime-7s, pointOfTime+3s]) —
        // kept: recognition/audio spilling past the span end still overlaps.
        windowed(pointOfTime.add(const Duration(seconds: 3)), 'straddle-end'),
        // Entirely after the span (window starts after coveredEnd).
        windowed(pointOfTime.add(const Duration(seconds: 11)), 'too-late'),
      ];

      final result = await writer.capture(
        trigger: NuiTrigger.autodetected,
        span: _span(
          requestedOffset: Duration.zero,
          requestedLength: const Duration(seconds: 120),
          coveredOffset: Duration.zero,
          coveredLength: const Duration(seconds: 40),
          clamped: true,
        ),
        pointOfTime: pointOfTime,
        transcriptLines: lines,
        difficulty: false,
        snrSeries: const [],
      );

      final text =
          File('${result.bundleDirPath}/transcript.txt').readAsStringSync();
      // Lines are stamped by their window START (true audio time), sorted by
      // start; the provisional header leads the file.
      final startStraddle = coveredStart.subtract(const Duration(seconds: 7));
      final startMiddle = coveredStart.add(const Duration(seconds: 15));
      final startStraddleEnd = pointOfTime.subtract(const Duration(seconds: 7));
      final expected = '# provisional: per-cycle transcript\n'
          '${startStraddle.toIso8601String()} straddle-start\n'
          '${startMiddle.toIso8601String()} middle\n'
          '${startStraddleEnd.toIso8601String()} straddle-end\n';
      expect(text, expected);
    });

    test('empty log still writes the provisional header alone', () async {
      final writer = buildWriter();
      final result = await writer.capture(
        trigger: NuiTrigger.autodetected,
        span: _span(),
        pointOfTime: DateTime.utc(2100, 1, 2, 6, 30, 45),
        transcriptLines: const [],
        difficulty: false,
        snrSeries: const [],
      );
      final text =
          File('${result.bundleDirPath}/transcript.txt').readAsStringSync();
      expect(text, '# provisional: per-cycle transcript\n');
    });
  });

  group('atomicity', () {
    test('encoder failure leaves no partial bundle and cleans the tmp tree',
        () async {
      final writer = buildWriter();
      stub.shouldThrow = true;

      await expectLater(
        writer.capture(
          trigger: NuiTrigger.autodetected,
          span: _span(),
          pointOfTime: DateTime.utc(2100, 1, 2, 6, 30, 45),
          transcriptLines: const [],
          difficulty: true,
          snrSeries: const [],
        ),
        throwsException,
      );

      final nuisDir = Directory('${tmp.path}/incidents');
      final liveEntries =
          nuisDir.existsSync() ? nuisDir.listSync() : const [];
      expect(liveEntries, isEmpty);

      final tmpRoot = Directory('${tmp.path}/incidents_tmp');
      final tmpEntries = tmpRoot.existsSync() ? tmpRoot.listSync() : const [];
      expect(tmpEntries, isEmpty);
    });
  });

  group('listBundleNames', () {
    test('ignores foreign files/directories and sorts with newest last',
        () async {
      final writerEarly = buildWriter();
      final writerLate = buildWriter();

      final early = await writerEarly.capture(
        trigger: NuiTrigger.autodetected,
        span: _span(),
        pointOfTime: DateTime.utc(2100, 1, 2, 1, 0, 0),
        transcriptLines: const [],
        difficulty: true,
        snrSeries: const [],
      );
      final late = await writerLate.capture(
        trigger: NuiTrigger.manualflag,
        span: _span(),
        pointOfTime: DateTime.utc(2100, 1, 2, 11, 0, 0),
        transcriptLines: const [],
        difficulty: true,
        snrSeries: const [],
      );

      final nuisDir = Directory('${tmp.path}/incidents');
      File('${nuisDir.path}/not-a-bundle.txt').writeAsStringSync('nope');
      Directory('${nuisDir.path}/some_other_dir').createSync();

      final names = await writerLate.listBundleNames();
      expect(names, [early.bundleName, late.bundleName]);
    });
  });

  group('enforceRetention', () {
    Future<List<String>> makeBundles(int n) async {
      final names = <String>[];
      for (var i = 0; i < n; i++) {
        final instant = DateTime.utc(2100, 1, 2, 1, 0, i);
        final result = await buildWriter().capture(
          trigger: NuiTrigger.autodetected,
          span: _span(),
          pointOfTime: instant,
          transcriptLines: const [],
          difficulty: true,
          snrSeries: const [],
        );
        names.add(result.bundleName);
      }
      return names;
    }

    test('cap 3 with 5 bundles deletes the 2 oldest, newest survive',
        () async {
      final names = await makeBundles(5);
      final writer = buildWriter();

      final deleted = await writer.enforceRetention(cap: 3);

      expect(deleted, [names[0], names[1]]);
      expect(await writer.listBundleNames(), [names[2], names[3], names[4]]);
    });

    test('enforceRetention twice is idempotent', () async {
      await makeBundles(5);
      final writer = buildWriter();

      final firstPrune = await writer.enforceRetention(cap: 3);
      expect(firstPrune, hasLength(2));
      final secondPrune = await writer.enforceRetention(cap: 3);
      expect(secondPrune, isEmpty);
      expect(await writer.listBundleNames(), hasLength(3));
    });

    test('cap 0 throws ArgumentError', () async {
      final writer = buildWriter();
      await expectLater(writer.enforceRetention(cap: 0), throwsArgumentError);
    });

    // A bundle is named by its POINT OF TIME, so a manual flag confirmed at a
    // position minutes back in the rolling buffer lands as the
    // lexicographically OLDEST directory on disk. The retention pass the
    // engine runs as part of that same capture would then delete the bundle
    // the capture just returned, leaving the analysis event pointing at a
    // directory that no longer exists. Cap at its minimum here, so the prune
    // has no slack at all to hide the exclusion.
    test('a write\'s own retention pass never deletes the bundle just written',
        () async {
      final writer = buildWriter();
      Future<String> write(
        DateTime pointOfTime,
        NuiTrigger trigger,
      ) async {
        final result = await writer.capture(
          trigger: trigger,
          span: _span(),
          pointOfTime: pointOfTime,
          transcriptLines: const [],
          difficulty: true,
          snrSeries: const [],
        );
        return result.bundleName;
      }

      final older = await write(
          DateTime.utc(2100, 1, 2, 1, 0, 0), NuiTrigger.autodetected);
      // The backdated flag: written last, sorts first.
      final backdated = await write(
          DateTime.utc(2100, 1, 2, 0, 0, 0), NuiTrigger.manualflag);
      expect(await writer.listBundleNames(), [backdated, older],
          reason: 'the just-written bundle really is the oldest by name');

      final deleted =
          await writer.enforceRetention(cap: 1, keepBundle: backdated);

      expect(deleted, [older],
          reason: 'the oldest OTHER bundle goes instead of the new one');
      expect(await writer.listBundleNames(), [backdated]);

      // And it is an ordinary prune candidate from the next write on: the
      // exclusion protects one pass, not the bundle forever.
      final next = await write(
          DateTime.utc(2100, 1, 2, 2, 0, 0), NuiTrigger.autodetected);
      expect(await writer.enforceRetention(cap: 1, keepBundle: next),
          [backdated]);
      expect(await writer.listBundleNames(), [next]);
    });
  });

  group('deleteBundle', () {
    test('removes exactly one bundle and returns true', () async {
      final writer = buildWriter();
      final result = await writer.capture(
        trigger: NuiTrigger.autodetected,
        span: _span(),
        pointOfTime: DateTime.utc(2100, 1, 2, 6, 30, 45),
        transcriptLines: const [],
        difficulty: true,
        snrSeries: const [],
      );

      final existed = await writer.deleteBundle(result.bundleName);

      expect(existed, isTrue);
      expect(Directory(result.bundleDirPath).existsSync(), isFalse);
    });

    test('returns false for an absent bundle', () async {
      final writer = buildWriter();
      final existed =
          await writer.deleteBundle('20260101T000000Z-autodetected');
      expect(existed, isFalse);
    });

    test('throws ArgumentError for names outside the bundle-name pattern',
        () async {
      final writer = buildWriter();
      await expectLater(writer.deleteBundle('a/b'), throwsArgumentError);
      await expectLater(writer.deleteBundle('../x'), throwsArgumentError);
    });
  });

  group('wipeAll', () {
    test('leaves incidents/ absent-or-empty and empties incidents_tmp/',
        () async {
      final writer = buildWriter();
      await writer.capture(
        trigger: NuiTrigger.autodetected,
        span: _span(),
        pointOfTime: DateTime.utc(2100, 1, 2, 6, 30, 45),
        transcriptLines: const [],
        difficulty: true,
        snrSeries: const [],
      );
      Directory('${tmp.path}/incidents_tmp/stale-leftover')
          .createSync(recursive: true);

      await writer.wipeAll();

      final nuisDir = Directory('${tmp.path}/incidents');
      final liveEntries =
          nuisDir.existsSync() ? nuisDir.listSync() : const [];
      expect(liveEntries, isEmpty);
      final tmpRoot = Directory('${tmp.path}/incidents_tmp');
      final tmpEntries = tmpRoot.existsSync() ? tmpRoot.listSync() : const [];
      expect(tmpEntries, isEmpty);
    });
  });

  group('sweepStaleTmp', () {
    test('removes a stale directory planted in incidents_tmp/', () async {
      final writer = buildWriter();
      final staleDir = Directory('${tmp.path}/incidents_tmp/crash-leftover');
      staleDir.createSync(recursive: true);
      File('${staleDir.path}/audio.m4a').writeAsStringSync('partial');

      await writer.sweepStaleTmp();

      final tmpRoot = Directory('${tmp.path}/incidents_tmp');
      final tmpEntries = tmpRoot.existsSync() ? tmpRoot.listSync() : const [];
      expect(tmpEntries, isEmpty);
    });
  });

  group('serialization', () {
    // Regression coverage for the concurrency bug: sweepStaleTmp() (run by
    // enforceRetention() after every capture) used to delete the *entire*
    // shared incidents_tmp/ root, with nothing stopping it from running
    // while another capture() was still assembling its bundle there. These
    // tests use a gated encoder to deterministically force that overlap and
    // confirm the writer's serial chain now rules it out.

    test(
        'enforceRetention queued behind an in-flight capture waits for it '
        'to finish instead of sweeping its tmp dir out from under it',
        () async {
      final gate = Completer<void>();
      final writer = NuiWriter(
        supportDirResolver: () async => tmp,
        encoder: _GatedEncoder(gate),
      );

      // Start a capture; its encoder parks on `gate` mid-assembly, well
      // before the tmp bundle is renamed into incidents/.
      final captureFuture = writer.capture(
        trigger: NuiTrigger.autodetected,
        span: _span(),
        pointOfTime: DateTime.utc(2100, 1, 2, 6, 30, 45),
        transcriptLines: const [],
        difficulty: true,
        snrSeries: const [],
      );

      // Without awaiting the capture, queue a retention pass behind it —
      // this is what DetectionEngine._pruneRetention does after every
      // capture. The writer's serial chain must make this wait rather than
      // sweeping incidents_tmp/ concurrently.
      final retentionFuture = writer.enforceRetention(cap: 50);

      gate.complete();

      final result = await captureFuture;
      final deleted = await retentionFuture;

      // The capture must have landed intact: if the sweep had run
      // concurrently instead of waiting, it would have deleted the tmp
      // bundle out from under the encoder, and this capture would have
      // thrown instead of returning a result.
      expect(Directory(result.bundleDirPath).existsSync(), isTrue);
      expect(
        File('${result.bundleDirPath}/snapshot.json').existsSync(),
        isTrue,
      );
      expect(await writer.listBundleNames(), [result.bundleName]);
      expect(deleted, isEmpty); // only one bundle exists; cap 50 keeps it.
    });

    test(
        'two concurrent capture() calls both complete as distinct bundles, '
        'no exception', () async {
      final gate = Completer<void>();
      final writer = NuiWriter(
        supportDirResolver: () async => tmp,
        encoder: _GatedEncoder(gate),
      );

      final captureA = writer.capture(
        trigger: NuiTrigger.autodetected,
        span: _span(),
        pointOfTime: DateTime.utc(2100, 1, 2, 6, 30, 45),
        transcriptLines: const [],
        difficulty: true,
        snrSeries: const [],
      );
      final captureB = writer.capture(
        trigger: NuiTrigger.manualflag,
        span: _span(),
        pointOfTime: DateTime.utc(2100, 1, 2, 6, 30, 45),
        transcriptLines: const [],
        difficulty: true,
        snrSeries: const [],
      );

      gate.complete();

      final resultA = await captureA;
      final resultB = await captureB;

      expect(resultA.bundleName, isNot(resultB.bundleName));
      expect(Directory(resultA.bundleDirPath).existsSync(), isTrue);
      expect(Directory(resultB.bundleDirPath).existsSync(), isTrue);
      expect(
        await writer.listBundleNames(),
        containsAll([resultA.bundleName, resultB.bundleName]),
      );
    });

    test(
        'wipeAll() from a SEPARATE writer instance waits for another '
        'instance\'s in-flight capture instead of sweeping its tmp dir out '
        'from under it', () async {
      final gate = Completer<void>();
      // Two independent NuiWriter instances pointed at the same
      // on-disk tree — standing in for the engine's writer and, say,
      // HistoryScreen's own `NuiWriter()`. The serial chain is keyed
      // by supportDirResolver's function IDENTITY, so both instances must
      // be given the exact same resolver closure (not two `() async =>
      // tmp` literals, which would be distinct objects and land on
      // separate chains) for this to matter — mirroring how every
      // production call site shares one resolver, the default
      // `getApplicationSupportDirectory` tear-off.
      Future<Directory> resolver() async => tmp;
      final writerA = NuiWriter(
        supportDirResolver: resolver,
        encoder: _GatedEncoder(gate),
      );
      final writerB = NuiWriter(
        supportDirResolver: resolver,
        encoder: stub,
      );

      // writerA starts a capture; its encoder parks on `gate` mid-assembly.
      final captureFuture = writerA.capture(
        trigger: NuiTrigger.autodetected,
        span: _span(),
        pointOfTime: DateTime.utc(2100, 1, 2, 6, 30, 45),
        transcriptLines: const [],
        difficulty: true,
        snrSeries: const [],
      );

      // Without awaiting writerA's capture, a DIFFERENT writer instance
      // wipes everything — e.g. the user confirming "Delete all" on
      // HistoryScreen while an auto-capture is mid-encode on the engine's
      // writer. If the two instances didn't share the serial chain, this
      // would delete writerA's in-flight incidents_tmp/<bundleName>/ right
      // out from under it.
      final wipeFuture = writerB.wipeAll();

      gate.complete();

      // Neither call may throw: with the old per-instance (or absent)
      // locking, writerA's capture would find its tmp bundle deleted mid-
      // write and throw when it tried to write into it. Awaiting both here
      // (in submission order) proves writerB's wipe waited for writerA's
      // capture to fully land — including its atomic rename — before
      // running.
      await captureFuture;
      await wipeFuture;

      final nuisDir = Directory('${tmp.path}/incidents');
      final liveEntries =
          nuisDir.existsSync() ? nuisDir.listSync() : const [];
      expect(liveEntries, isEmpty);
      final tmpRoot = Directory('${tmp.path}/incidents_tmp');
      final tmpEntries = tmpRoot.existsSync() ? tmpRoot.listSync() : const [];
      expect(tmpEntries, isEmpty);
    });
  });

  group('snapshot decision', () {
    test('an auto trigger records source, latency and evidence', () async {
      final dir = await Directory.systemTemp.createTemp('decision_writer');
      final writer = NuiWriter(
        supportDirResolver: () async => dir,
        encoder: _StubEncoder(),
      );
      final result = await writer.capture(
        trigger: NuiTrigger.autodetected,
        span: _span(),
        pointOfTime: DateTime.utc(2100, 1, 16, 0, 0, 0),
        transcriptLines: const [],
        difficulty: true,
        snrSeries: const [
          [1, 2, 3, 4, 5, 6, 7, 8]
        ],
        decision: const NuiDecision(
          source: 'llm',
          latencyMs: 3590,
          evidence: 'Was hast du gesagt?',
        ),
      );
      final snapshot = jsonDecode(
              await File('${result.bundleDirPath}/snapshot.json').readAsString())
          as Map<String, Object?>;
      expect(snapshot['schema_version'], 3);
      final decision = snapshot['decision'] as Map<String, Object?>;
      expect(decision['source'], 'llm');
      expect(decision['latency_ms'], 3590);
      expect(decision['evidence'], 'Was hast du gesagt?');
      expect(decision.containsKey('reason'), false,
          reason: 'an LLM verdict has nothing to explain');
    });

    test('a fallback records WHICH fallback it was', () async {
      // `source: rule_fallback` alone cannot separate "the LLM was busy with
      // an earlier cycle and was never asked" from "the LLM was asked and ran
      // out of time". A run of fallback
      // bundles is only diagnosable if the bundles say which.
      final dir = await Directory.systemTemp.createTemp('decision_reason');
      final writer = NuiWriter(
        supportDirResolver: () async => dir,
        encoder: _StubEncoder(),
      );
      final result = await writer.capture(
        trigger: NuiTrigger.autodetected,
        span: _span(),
        pointOfTime: DateTime.utc(2100, 1, 16, 0, 2, 0),
        transcriptLines: const [],
        difficulty: true,
        snrSeries: const [],
        decision: const NuiDecision(
          source: 'rule_fallback',
          latencyMs: 2,
          evidence: 'hä',
          reason: 'llm_busy',
        ),
      );
      final snapshot = jsonDecode(
              await File('${result.bundleDirPath}/snapshot.json').readAsString())
          as Map<String, Object?>;
      final decision = snapshot['decision'] as Map<String, Object?>;
      expect(decision['source'], 'rule_fallback');
      expect(decision['reason'], 'llm_busy');
    });

    test('a manual flag omits the decision entirely', () async {
      // Not written with nulls: "the user marked this" and "the classifier
      // decided and we did not record how" must stay distinguishable.
      final dir = await Directory.systemTemp.createTemp('decision_manual');
      final writer = NuiWriter(
        supportDirResolver: () async => dir,
        encoder: _StubEncoder(),
      );
      final result = await writer.capture(
        trigger: NuiTrigger.manualflag,
        span: _span(),
        pointOfTime: DateTime.utc(2100, 1, 16, 0, 0, 0),
        transcriptLines: const [],
        difficulty: true,
        snrSeries: const [],
      );
      final snapshot = jsonDecode(
              await File('${result.bundleDirPath}/snapshot.json').readAsString())
          as Map<String, Object?>;
      expect(snapshot.containsKey('decision'), false);
    });
  });
}
