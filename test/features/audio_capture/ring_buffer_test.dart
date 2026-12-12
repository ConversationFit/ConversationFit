import 'package:conversationfit/features/audio_capture/ring_buffer.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('RingBuffer', () {
    test('new buffer is empty', () {
      final b = RingBuffer(
        windowSize: const Duration(seconds: 60),
        sampleRateHz: 16000,
      );
      expect(b.filledSamples, 0);
      expect(b.snapshot(), isEmpty);
    });

    test('push less than capacity returns input in chronological order', () {
      final b = RingBuffer(
        windowSize: const Duration(seconds: 60),
        sampleRateHz: 16000,
      );
      b.push([1, 2, 3, 4, 5]);
      expect(b.filledSamples, 5);
      expect(b.snapshot(), [1, 2, 3, 4, 5]);
    });

    test('push exactly capacity returns input in chronological order', () {
      final b = RingBuffer(
        windowSize: const Duration(seconds: 60),
        sampleRateHz: 100,
      );
      final input = List<int>.generate(6000, (i) => i);
      b.push(input);
      expect(b.filledSamples, 6000);
      expect(b.snapshot(), input);
    });

    test('push more than capacity overwrites the oldest samples', () {
      final b = RingBuffer(
        windowSize: const Duration(seconds: 60),
        sampleRateHz: 100,
      );
      b.push(List<int>.generate(9000, (i) => i));
      expect(b.filledSamples, 6000);
      expect(b.snapshot(), List<int>.generate(6000, (i) => i + 3000));
    });

    test('multiple pushes concatenate in chronological order', () {
      final b = RingBuffer(
        windowSize: const Duration(seconds: 60),
        sampleRateHz: 16000,
      );
      b.push([1, 2, 3]);
      b.push([4, 5, 6]);
      expect(b.snapshot(), [1, 2, 3, 4, 5, 6]);
    });

    test('clear empties the buffer', () {
      final b = RingBuffer(
        windowSize: const Duration(seconds: 60),
        sampleRateHz: 16000,
      );
      b.push([1, 2, 3]);
      b.clear();
      expect(b.filledSamples, 0);
      expect(b.snapshot(), isEmpty);
    });

    test('clear after wrap empties the buffer', () {
      final b = RingBuffer(
        windowSize: const Duration(seconds: 60),
        sampleRateHz: 100,
      );
      b.push(List<int>.generate(9000, (i) => i));
      b.clear();
      expect(b.filledSamples, 0);
      expect(b.snapshot(), isEmpty);
    });

    test('rejects windowSize shorter than 60 seconds', () {
      expect(
        () => RingBuffer(
          windowSize: const Duration(seconds: 59),
          sampleRateHz: 16000,
        ),
        throwsArgumentError,
      );
    });

    test('rejects windowSize longer than 600 seconds', () {
      expect(
        () => RingBuffer(
          windowSize: const Duration(seconds: 601),
          sampleRateHz: 16000,
        ),
        throwsArgumentError,
      );
    });

    test('accepts the 60 second floor', () {
      expect(
        () => RingBuffer(
          windowSize: const Duration(seconds: 60),
          sampleRateHz: 16000,
        ),
        returnsNormally,
      );
    });

    test('accepts the 600 second cap', () {
      expect(
        () => RingBuffer(
          windowSize: const Duration(seconds: 600),
          sampleRateHz: 16000,
        ),
        returnsNormally,
      );
    });

    test('rejects non-positive sample rate', () {
      expect(
        () => RingBuffer(
          windowSize: const Duration(seconds: 60),
          sampleRateHz: 0,
        ),
        throwsArgumentError,
      );
      expect(
        () => RingBuffer(
          windowSize: const Duration(seconds: 60),
          sampleRateHz: -1,
        ),
        throwsArgumentError,
      );
    });

    test('filledDuration tracks samples', () {
      final b = RingBuffer(
        windowSize: const Duration(seconds: 60),
        sampleRateHz: 100,
      );
      b.push(List<int>.generate(150, (_) => 0));
      expect(b.filledDuration, const Duration(milliseconds: 1500));
    });
  });

  group('RingBuffer.readSpan', () {
    test('fully inside content returns exact requested coverage', () {
      final b = RingBuffer(
        windowSize: const Duration(seconds: 60),
        sampleRateHz: 100,
      );
      // 10 s of content: samples 0..999, newest is 999.
      b.push(List<int>.generate(1000, (i) => i));
      final span = b.readSpan(
        offsetFromNewest: const Duration(seconds: 2),
        length: const Duration(seconds: 3),
      );
      expect(span.clamped, isFalse);
      expect(span.coveredOffset, const Duration(seconds: 2));
      expect(span.coveredLength, const Duration(seconds: 3));
      // [newest-2s-3s, newest-2s] = samples [500, 800) → indices 500..799.
      expect(span.samples, List<int>.generate(300, (i) => i + 500));
      expect(span.sampleRateHz, 100);
      expect(span.requestedOffset, const Duration(seconds: 2));
      expect(span.requestedLength, const Duration(seconds: 3));
    });

    test('underfilled buffer clamps length and reports covered span', () {
      final b = RingBuffer(
        windowSize: const Duration(seconds: 60),
        sampleRateHz: 100,
      );
      // Only 4 s captured so far.
      b.push(List<int>.generate(400, (i) => i));
      final span = b.readSpan(
        offsetFromNewest: Duration.zero,
        length: const Duration(seconds: 10),
      );
      expect(span.clamped, isTrue);
      expect(span.coveredOffset, Duration.zero);
      expect(span.coveredLength, const Duration(seconds: 4));
      expect(span.samples, List<int>.generate(400, (i) => i));
    });

    test('offset beyond content yields empty and clamped', () {
      final b = RingBuffer(
        windowSize: const Duration(seconds: 60),
        sampleRateHz: 100,
      );
      b.push(List<int>.generate(400, (i) => i)); // 4 s captured.
      final span = b.readSpan(
        offsetFromNewest: const Duration(seconds: 10),
        length: const Duration(seconds: 2),
      );
      expect(span.samples, isEmpty);
      expect(span.coveredLength, Duration.zero);
      expect(span.clamped, isTrue);
    });

    test('offset+length partially overlapping content returns the overlap',
        () {
      final b = RingBuffer(
        windowSize: const Duration(seconds: 60),
        sampleRateHz: 100,
      );
      b.push(List<int>.generate(1000, (i) => i)); // 10 s captured.
      // Requested range [newest-12s, newest-9s] only overlaps the last 1 s
      // of available content.
      final span = b.readSpan(
        offsetFromNewest: const Duration(seconds: 9),
        length: const Duration(seconds: 3),
      );
      expect(span.clamped, isTrue);
      expect(span.coveredOffset, const Duration(seconds: 9));
      expect(span.coveredLength, const Duration(seconds: 1));
      expect(span.samples, List<int>.generate(100, (i) => i));
    });

    test('samples are returned in chronological order', () {
      final b = RingBuffer(
        windowSize: const Duration(seconds: 60),
        sampleRateHz: 100,
      );
      b.push(List<int>.generate(500, (i) => i));
      final span = b.readSpan(
        offsetFromNewest: Duration.zero,
        length: const Duration(seconds: 5),
      );
      for (var i = 1; i < span.samples.length; i++) {
        expect(span.samples[i], span.samples[i - 1] + 1);
      }
    });

    test('zero-length request at a covered offset returns empty, unclamped',
        () {
      final b = RingBuffer(
        windowSize: const Duration(seconds: 60),
        sampleRateHz: 100,
      );
      b.push(List<int>.generate(1000, (i) => i));
      final span = b.readSpan(
        offsetFromNewest: const Duration(seconds: 2),
        length: Duration.zero,
      );
      expect(span.samples, isEmpty);
      expect(span.coveredLength, Duration.zero);
      expect(span.coveredOffset, const Duration(seconds: 2));
      expect(span.clamped, isFalse);
    });

    test('zero-length request beyond content is clamped', () {
      final b = RingBuffer(
        windowSize: const Duration(seconds: 60),
        sampleRateHz: 100,
      );
      b.push(List<int>.generate(400, (i) => i)); // 4 s captured.
      final span = b.readSpan(
        offsetFromNewest: const Duration(seconds: 10),
        length: Duration.zero,
      );
      expect(span.samples, isEmpty);
      expect(span.clamped, isTrue);
    });

    test('rejects negative offsetFromNewest', () {
      final b = RingBuffer(
        windowSize: const Duration(seconds: 60),
        sampleRateHz: 100,
      );
      expect(
        () => b.readSpan(
          offsetFromNewest: const Duration(seconds: -1),
          length: const Duration(seconds: 1),
        ),
        throwsArgumentError,
      );
    });

    test('rejects negative length', () {
      final b = RingBuffer(
        windowSize: const Duration(seconds: 60),
        sampleRateHz: 100,
      );
      expect(
        () => b.readSpan(
          offsetFromNewest: Duration.zero,
          length: const Duration(seconds: -1),
        ),
        throwsArgumentError,
      );
    });
  });
}
