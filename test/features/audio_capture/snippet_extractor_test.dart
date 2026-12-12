import 'package:conversationfit/features/audio_capture/ring_buffer.dart';
import 'package:conversationfit/features/audio_capture/snippet_extractor.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('extractSnippet', () {
    test('returns the most recent 30s by default', () {
      final b = RingBuffer(
        windowSize: const Duration(seconds: 60),
        sampleRateHz: 100,
      );
      b.push(List<int>.generate(6000, (i) => i));
      final s = extractSnippet(b);
      expect(s.samples, hasLength(3000));
      expect(s.samples.first, 3000);
      expect(s.samples.last, 5999);
      expect(s.sampleRateHz, 100);
      expect(s.duration, const Duration(seconds: 30));
    });

    test('returns whatever the buffer holds when it is shorter than length',
        () {
      final b = RingBuffer(
        windowSize: const Duration(seconds: 60),
        sampleRateHz: 100,
      );
      b.push(List<int>.generate(300, (i) => i));
      final s = extractSnippet(b);
      expect(s.samples, hasLength(300));
      expect(s.duration, const Duration(seconds: 3));
    });

    test('honours an explicit length argument', () {
      final b = RingBuffer(
        windowSize: const Duration(seconds: 60),
        sampleRateHz: 100,
      );
      b.push(List<int>.generate(2000, (i) => i));
      final s = extractSnippet(b, length: const Duration(seconds: 5));
      expect(s.samples, hasLength(500));
      expect(s.duration, const Duration(seconds: 5));
    });

    test('rejects non-positive length', () {
      final b = RingBuffer(
        windowSize: const Duration(seconds: 60),
        sampleRateHz: 100,
      );
      expect(
        () => extractSnippet(b, length: Duration.zero),
        throwsArgumentError,
      );
      expect(
        () => extractSnippet(b, length: const Duration(seconds: -1)),
        throwsArgumentError,
      );
    });

    test('capturedAt is set around now()', () {
      final b = RingBuffer(
        windowSize: const Duration(seconds: 60),
        sampleRateHz: 100,
      );
      b.push(List<int>.filled(100, 0));
      final before = DateTime.now();
      final s = extractSnippet(b);
      final after = DateTime.now();
      expect(
        s.capturedAt.isAfter(before.subtract(const Duration(seconds: 1))),
        isTrue,
      );
      expect(
        s.capturedAt.isBefore(after.add(const Duration(seconds: 1))),
        isTrue,
      );
    });
  });
}
