import 'dart:convert';
import 'dart:io';

import 'package:conversationfit/features/analysis/noise_level.dart';
import 'package:conversationfit/features/audio_capture/ring_buffer.dart';
import 'package:conversationfit/features/nuis/nui_reader.dart';
import 'package:conversationfit/features/nuis/nui_severity.dart';
import 'package:conversationfit/features/nuis/nui_writer.dart';
import 'package:conversationfit/features/nuis/snippet_encoder.dart';
import 'package:flutter_test/flutter_test.dart';

/// Same marker-file stub as nui_writer_test.dart — writes a fixture
/// bundle without a real platform encoder.
class _StubEncoder implements SnippetEncoder {
  String format = EncodeResult.formatAac;

  @override
  Future<EncodeResult> encodeToFile({
    required List<int> samples,
    required int sampleRateHz,
    required String outPathWithoutExtension,
  }) async {
    final ext = format == EncodeResult.formatAac ? '.m4a' : '.wav';
    final path = '$outPathWithoutExtension$ext';
    await File(path).writeAsString('marker');
    return EncodeResult(path: path, format: format);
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
  late Directory tmp;
  late _StubEncoder stub;
  late NuiWriter writer;
  late NuiReader reader;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('NUI_reader_test');
    stub = _StubEncoder();
    writer = NuiWriter(
      supportDirResolver: () async => tmp,
      encoder: stub,
    );
    reader = NuiReader(supportDirResolver: () async => tmp);
  });

  tearDown(() {
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  group('listNUIs', () {
    test('empty tree returns an empty list', () async {
      expect(await reader.listNuis(), isEmpty);
    });

    test('parses timestamp and trigger from the bundle name, newest first',
        () async {
      final first = await writer.capture(
        trigger: NuiTrigger.autodetected,
        span: _span(),
        pointOfTime: DateTime.utc(2100, 1, 2, 6, 30, 45),
        transcriptLines: const [],
        difficulty: true,
        snrSeries: const [],
      );
      writer = NuiWriter(
        supportDirResolver: () async => tmp,
        encoder: stub,
      );
      final second = await writer.capture(
        trigger: NuiTrigger.manualflag,
        span: _span(),
        pointOfTime: DateTime.utc(2100, 1, 2, 6, 31, 0),
        transcriptLines: const [],
        difficulty: true,
        snrSeries: const [],
      );

      final nuis = await reader.listNuis();
      expect(nuis, hasLength(2));
      // Newest first.
      expect(nuis[0].bundleName, second.bundleName);
      expect(nuis[0].trigger, NuiTrigger.manualflag);
      expect(nuis[0].timestamp, DateTime.utc(2100, 1, 2, 6, 31, 0));
      expect(nuis[1].bundleName, first.bundleName);
      expect(nuis[1].trigger, NuiTrigger.autodetected);
      expect(nuis[1].timestamp, DateTime.utc(2100, 1, 2, 6, 30, 45));
    });

    test('reads the level off snapshot.json', () async {
      await writer.capture(
        trigger: NuiTrigger.autodetected,
        span: _span(),
        pointOfTime: DateTime.utc(2100, 1, 2, 6, 30, 45),
        transcriptLines: const [],
        rmsDbfs: -40.0,
        difficulty: true,
        snrSeries: const [],
      );

      final nuis = await reader.listNuis();
      expect(nuis.single.rmsDbfs, -40.0);
    });

    test('reads severity off snapshot.json', () async {
      final result = await writer.capture(
        trigger: NuiTrigger.autodetected,
        span: _span(),
        pointOfTime: DateTime.utc(2100, 1, 2, 6, 30, 45),
        transcriptLines: const [],
        difficulty: true,
        snrSeries: const [],
        severity: NuiSeverity.medium,
      );
      final json = jsonDecode(
              File('${result.bundleDirPath}/snapshot.json').readAsStringSync())
          as Map<String, dynamic>;
      expect(json['severity'], 'medium');
      expect((await reader.listNuis()).single.severity, NuiSeverity.medium);
    });

    test('a snapshot without or with an unknown severity lists none',
        () async {
      final result = await writer.capture(
        trigger: NuiTrigger.autodetected,
        span: _span(),
        pointOfTime: DateTime.utc(2100, 1, 2, 6, 30, 45),
        transcriptLines: const [],
        difficulty: true,
        snrSeries: const [],
      );
      final file = File('${result.bundleDirPath}/snapshot.json');
      final json = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
      expect(json.containsKey('severity'), isFalse);
      expect((await reader.listNuis()).single.severity, isNull);

      file.writeAsStringSync(jsonEncode(json..['severity'] = 'severe'));
      final listed = (await reader.listNuis()).single;
      expect(listed.severity, isNull);
    });

    test('old env keys in a snapshot are ignored', () async {
      final result = await writer.capture(
        trigger: NuiTrigger.autodetected,
        span: _span(),
        pointOfTime: DateTime.utc(2100, 1, 2, 6, 30, 45),
        transcriptLines: const [],
        difficulty: true,
        snrSeries: const [],
      );
      final file = File('${result.bundleDirPath}/snapshot.json');
      final json = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>
        ..['env_label'] = 'Telefon'
        ..['env_source'] = 'user'
        ..['rms_dbfs'] = -24;
      file.writeAsStringSync(jsonEncode(json));

      final nuis = await reader.listNuis();
      expect(nuis.single.rmsDbfs, -24.0);
      expect(noiseLevelOf(nuis.single.rmsDbfs), NoiseLevel.loud);
    });

    test('a bundle with an unreadable snapshot is still listed, level null',
        () async {
      final result = await writer.capture(
        trigger: NuiTrigger.autodetected,
        span: _span(),
        pointOfTime: DateTime.utc(2100, 1, 2, 6, 30, 45),
        transcriptLines: const [],
        difficulty: true,
        snrSeries: const [],
      );
      await File('${result.bundleDirPath}/snapshot.json')
          .writeAsString('not json');

      final nuis = await reader.listNuis();
      expect(nuis, hasLength(1));
      expect(nuis.single.bundleName, result.bundleName);
      expect(nuis.single.rmsDbfs, isNull);
    });

    test('ignores foreign entries under incidents/', () async {
      await writer.capture(
        trigger: NuiTrigger.autodetected,
        span: _span(),
        pointOfTime: DateTime.utc(2100, 1, 2, 6, 30, 45),
        transcriptLines: const [],
        difficulty: true,
        snrSeries: const [],
      );
      await Directory('${tmp.path}/incidents/not-a-bundle')
          .create(recursive: true);
      await File('${tmp.path}/incidents/stray.txt').writeAsString('x');

      final nuis = await reader.listNuis();
      expect(nuis, hasLength(1));
    });
  });

  group('readNUI', () {
    test('reads audio path/format, transcript text, and snapshot', () async {
      final result = await writer.capture(
        trigger: NuiTrigger.autodetected,
        span: _span(),
        pointOfTime: DateTime.utc(2100, 1, 2, 6, 30, 45),
        transcriptLines: const [],
        difficulty: true,
        snrSeries: const [
          [1, 2, 3, 4, 5, 6, 7, 8],
        ],
      );

      final detail = await reader.readNui(result.bundleName);
      expect(detail.bundleName, result.bundleName);
      expect(detail.audioPath, '${result.bundleDirPath}/audio.m4a');
      expect(detail.audioFormat, EncodeResult.formatAac);
      expect(File(detail.audioPath).existsSync(), isTrue);
      expect(detail.transcriptText, isEmpty);
      expect(detail.snapshot['trigger'], 'autodetected');
      expect(
        detail.snapshot['freq_summary_series_db'],
        [
          [1, 2, 3, 4, 5, 6, 7, 8],
        ],
      );
    });

    test('round-trips a marked window written by the writer', () async {
      final pointOfTime = DateTime.utc(2100, 1, 2, 6, 30, 45);
      final result = await writer.capture(
        trigger: NuiTrigger.autodetected,
        span: _span(),
        pointOfTime: pointOfTime,
        transcriptLines: const [],
        difficulty: true,
        snrSeries: const [],
        // `_span()` here covers 10 s, so a 4 s classified window ending at
        // the audio end lands at 6 s–10 s.
        markedStart: pointOfTime.subtract(const Duration(seconds: 4)),
        markedEnd: pointOfTime,
      );

      final detail = await reader.readNui(result.bundleName);
      expect(
        detail.markedWindow,
        const MarkedWindow(
          start: Duration(seconds: 6),
          end: Duration(seconds: 10),
        ),
      );
      expect(detail.markedWindow!.isPoint, isFalse);
    });

    test('a bundle written without a marked window reads back null', () async {
      final result = await writer.capture(
        trigger: NuiTrigger.autodetected,
        span: _span(),
        pointOfTime: DateTime.utc(2100, 1, 2, 6, 30, 45),
        transcriptLines: const [],
        difficulty: true,
        snrSeries: const [],
      );

      final detail = await reader.readNui(result.bundleName);
      expect(detail.markedWindow, isNull);
    });

    test(
        'a malformed marked window reads back null, leaving the rest of the '
        'detail intact', () async {
      // Every shape a hand-edited or corrupted snapshot can take. None may
      // make the NUI unopenable — the audio is what the operator came
      // for.
      const malformed = <Object>[
        'not an object',
        <String, Object?>{'start_ms': 1000}, // end missing
        <String, Object?>{'end_ms': 1000}, // start missing
        <String, Object?>{'start_ms': 'x', 'end_ms': 2000}, // wrong type
        <String, Object?>{'start_ms': -500, 'end_ms': 2000}, // negative
        <String, Object?>{'start_ms': 5000, 'end_ms': 2000}, // inverted
      ];

      for (final bad in malformed) {
        final result = await writer.capture(
          trigger: NuiTrigger.autodetected,
          span: _span(),
          pointOfTime: DateTime.utc(2100, 1, 2, 6, 30, 45),
          transcriptLines: const [],
          difficulty: true,
          snrSeries: const [],
        );
        final path = '${result.bundleDirPath}/snapshot.json';
        final snapshot =
            jsonDecode(await File(path).readAsString()) as Map<String, Object?>;
        snapshot['marked_window'] = bad;
        await File(path).writeAsString(jsonEncode(snapshot));

        final detail = await reader.readNui(result.bundleName);
        expect(detail.markedWindow, isNull, reason: 'for $bad');
        expect(detail.snapshot['trigger'], 'autodetected', reason: 'for $bad');

        await writer.deleteBundle(result.bundleName);
      }
    });

    // Overwrites a captured bundle's transcript.txt with [raw] and returns the
    // bundle name — lets these tests exercise each transcript state
    // (provisional header, legacy headerless, full transcription).
    Future<String> bundleWithTranscript(String raw) async {
      final result = await writer.capture(
        trigger: NuiTrigger.autodetected,
        span: _span(),
        pointOfTime: DateTime.utc(2100, 1, 2, 6, 30, 45),
        transcriptLines: const [],
        difficulty: true,
        snrSeries: const [],
      );
      await File('${result.bundleDirPath}/transcript.txt').writeAsString(raw);
      return result.bundleName;
    }

    test('a freshly captured bundle reads as provisional, header stripped',
        () async {
      final name = await bundleWithTranscript(
          '# provisional: per-cycle transcript\n'
          '2100-01-02T06:30:05.000Z Hallo?\n');
      final detail = await reader.readNui(name);
      expect(detail.transcriptIsProvisional, isTrue);
      // The raw header line is not exposed to the UI.
      expect(detail.transcriptText, '2100-01-02T06:30:05.000Z Hallo?\n');
    });

    test('a Turbo file is read beside the review transcript', () async {
      final name = await bundleWithTranscript(
          '# transcribed from audio: small-q5_1 x decode_ms=37200\n'
          '[0:00–0:02] small\n');
      final dir = File((await reader.readNui(name)).audioPath).parent.path;
      File('$dir/transcript_turbo.txt').writeAsStringSync(
          '# transcribed from audio: large-v3-turbo-q5_0 x decode_ms=286500\n'
          '[0:00–0:02] turbo\n');
      final detail = await reader.readNui(name);
      expect(detail.transcriptText, '[0:00–0:02] small\n');
      expect(detail.transcriptDecodeMs, 37200);
      expect(detail.turboTranscriptText, '[0:00–0:02] turbo\n');
      expect(detail.turboDecodeMs, 286500);
    });

    test('a transcript.txt holding Turbo reads as the Turbo one', () async {
      final name = await bundleWithTranscript(
          '# transcribed from audio: large-v3-turbo-q5_0 x\n'
          '[0:00–0:02] turbo\n');
      final detail = await reader.readNui(name);
      expect(detail.turboTranscriptText, '[0:00–0:02] turbo\n');
      expect(detail.turboDecodeMs, isNull);
      expect(detail.transcriptModel, 'large-v3-turbo-q5_0');
    });

    test('with no Turbo run there is no Turbo transcript', () async {
      final name = await bundleWithTranscript(
          '# transcribed from audio: small-q5_1 x\n[0:00–0:02] small\n');
      final detail = await reader.readNui(name);
      expect(detail.turboTranscriptText, isNull);
      expect(detail.transcriptDecodeMs, isNull);
    });

    test('a legacy headerless bundle reads as provisional, verbatim body',
        () async {
      final name =
          await bundleWithTranscript('2100-01-02T06:30:05.000Z old line\n');
      final detail = await reader.readNui(name);
      expect(detail.transcriptIsProvisional, isTrue);
      expect(detail.transcriptText, '2100-01-02T06:30:05.000Z old line\n');
    });

    test('a transcribed-from-audio bundle reads as full, header stripped',
        () async {
      final name = await bundleWithTranscript(
          '# transcribed from audio: tiny-q5_1 2100-01-02T06:35:00.000Z\n'
          '[0:00–0:05] Hallo, wie geht es dir?\n');
      final detail = await reader.readNui(name);
      expect(detail.transcriptIsProvisional, isFalse);
      expect(detail.transcriptText, '[0:00–0:05] Hallo, wie geht es dir?\n');
    });

    test('resolves the wav path when the format is pcm16-wav', () async {
      stub.format = EncodeResult.formatWav;
      final result = await writer.capture(
        trigger: NuiTrigger.manualflag,
        span: _span(),
        pointOfTime: DateTime.utc(2100, 1, 2, 6, 30, 45),
        transcriptLines: const [],
        difficulty: false,
        snrSeries: const [],
      );

      final detail = await reader.readNui(result.bundleName);
      expect(detail.audioPath, '${result.bundleDirPath}/audio.wav');
      expect(detail.audioFormat, EncodeResult.formatWav);
    });

    test('rejects a bundle name with a path separator', () async {
      expect(
        () => reader.readNui('../etc/passwd'),
        throwsArgumentError,
      );
    });

    test('throws when the bundle does not exist', () async {
      expect(
        () => reader.readNui('21000102T063045Z-autodetected'),
        throwsStateError,
      );
    });
  });
}
