import 'package:conversationfit/features/nuis/transcript_format.dart';
import 'package:conversationfit/features/stt/stt_engine.dart';
import 'package:flutter_test/flutter_test.dart';

SttSegment _seg(double fromSec, double toSec, String text) => SttSegment(
      from: Duration(microseconds: (fromSec * 1e6).round()),
      to: Duration(microseconds: (toSec * 1e6).round()),
      text: text,
    );

void main() {
  group('transcript header constants', () {
    test('carry the exact wire values consumers depend on', () {
      expect(provisionalTranscriptHeader, '# provisional: per-cycle transcript');
      expect(fullTranscriptHeaderPrefix, '# transcribed from audio:');
    });
  });

  group('transcriptDecodeMsOf and headings', () {
    test('reads decode_ms after the timestamp', () {
      expect(
          transcriptDecodeMsOf('# transcribed from audio: small-q5_1 '
              '2026-01-15T20:00:00.000Z decode_ms=37200\n[0:00] x\n'),
          37200);
    });

    test('an old header without it, and non-full content, give null', () {
      expect(
          transcriptDecodeMsOf(
              '# transcribed from audio: small-q5_1 2026-01-15T20:00:00.000Z\n'),
          isNull);
      expect(transcriptDecodeMsOf('$provisionalTranscriptHeader\n'), isNull);
      expect(transcriptDecodeMsOf(''), isNull);
    });

    test('the model token stays parseable next to decode_ms', () {
      const h = '# transcribed from audio: large-v3-turbo-q5_0 '
          '2026-01-15T20:00:00.000Z decode_ms=5\n';
      expect(transcriptModelOf(h), 'large-v3-turbo-q5_0');
      expect(isTurboTranscriptModel(transcriptModelOf(h)), isTrue);
    });

    test('headings name the model and the time, and omit unknowns', () {
      expect(transcriptHeading('small', 37200), 'small (37.2 s)');
      expect(transcriptHeading('small', null), 'small');
      expect(liveTranscriptHeading('base', 10700), 'Live transcript (base, 10.7 s)');
      expect(liveTranscriptHeading(null, null), 'Live transcript');
      expect(liveTranscriptHeading(null, null, rejected: true),
          'Live transcript (rejected: unreliable)');
      expect(turboTranscriptHeading('large-v3-turbo-q5_0', 286500),
          'Turbo, large-v3-turbo (286.5 s)');
      expect(turboTranscriptHeading(null, null), 'Turbo');
      expect(transcriptModelName('small-q5_1'), 'small');
    });
  });

  group('transcriptIsProvisional', () {
    test('empty or blank content is provisional', () {
      expect(transcriptIsProvisional(''), isTrue);
      expect(transcriptIsProvisional('   \n  \n'), isTrue);
    });

    test('a legacy headerless body is provisional', () {
      expect(
        transcriptIsProvisional('2100-01-02T06:30:05.000Z old line\n'),
        isTrue,
      );
    });

    test('the provisional header is provisional', () {
      expect(
        transcriptIsProvisional('$provisionalTranscriptHeader\n'
            '2100-01-02T06:30:05.000Z Hallo?\n'),
        isTrue,
      );
    });

    test('a full-transcription header is NOT provisional', () {
      expect(
        transcriptIsProvisional(
            '$fullTranscriptHeaderPrefix tiny-q5_1 2100-01-02T06:35:00.000Z\n'
            '[0:00–0:05] Hallo\n'),
        isFalse,
      );
    });

    test('classification keys on the first non-empty line only', () {
      // A full header not on the first line does not count as full.
      expect(
        transcriptIsProvisional(
            'some stray line\n$fullTranscriptHeaderPrefix tiny\n'),
        isTrue,
      );
    });
  });

  group('collapseRepeats', () {
    test('merges three identical segments into one spanning first→last', () {
      final result = collapseRepeats([
        _seg(0.0, 2.0, 'wiederholte Zeile'),
        _seg(2.0, 4.0, 'wiederholte Zeile'),
        _seg(4.0, 6.0, 'wiederholte Zeile'),
      ]);
      expect(result.length, 1);
      expect(result.single.from, Duration.zero);
      expect(result.single.to, const Duration(seconds: 6));
      expect(result.single.text, 'wiederholte Zeile',
          reason: 'first run member text is kept');
    });

    test('leaves distinct texts untouched', () {
      final input = [
        _seg(0.0, 2.0, 'Hallo'),
        _seg(2.0, 4.0, 'Welt'),
        _seg(4.0, 6.0, 'wie gehts'),
      ];
      final result = collapseRepeats(input);
      expect(result.map((s) => s.text), ['Hallo', 'Welt', 'wie gehts']);
      expect(result.map((s) => s.from), input.map((s) => s.from));
      expect(result.map((s) => s.to), input.map((s) => s.to));
    });

    test('matches case- and whitespace-insensitively', () {
      final result = collapseRepeats([
        _seg(0.0, 2.0, 'Hallo Welt'),
        _seg(2.0, 4.0, 'hallo   welt'),
        _seg(4.0, 6.0, '  HALLO WELT  '),
      ]);
      expect(result.length, 1);
      expect(result.single.from, Duration.zero);
      expect(result.single.to, const Duration(seconds: 6));
      expect(result.single.text, 'Hallo Welt');
    });

    test('collapses only consecutive runs, not non-adjacent repeats', () {
      final result = collapseRepeats([
        _seg(0.0, 2.0, 'A'),
        _seg(2.0, 4.0, 'A'),
        _seg(4.0, 6.0, 'B'),
        _seg(6.0, 8.0, 'A'),
      ]);
      expect(result.map((s) => s.text), ['A', 'B', 'A']);
      expect(result[0].to, const Duration(seconds: 4),
          reason: 'first run of two A merged');
      expect(result[2].from, const Duration(seconds: 6),
          reason: 'the later A is its own segment');
    });

    test('empty input yields empty', () {
      expect(collapseRepeats(const []), isEmpty);
    });
  });
}
