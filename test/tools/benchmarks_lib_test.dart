import 'package:flutter_test/flutter_test.dart';

import '../../tools/benchmarks_lib.dart';

void main() {
  group('wordErrorRate', () {
    test('identical text → 0.0', () {
      expect(wordErrorRate(reference: 'hallo welt', hypothesis: 'hallo welt'),
          0.0);
    });
    test('one substitution → 1/2', () {
      expect(wordErrorRate(reference: 'hallo welt', hypothesis: 'hallo erde'),
          0.5);
    });
    test('insertion → 1/2', () {
      expect(
          wordErrorRate(
              reference: 'hallo welt', hypothesis: 'hallo welt heute'),
          0.5);
    });
    test('deletion → 1/2', () {
      expect(
          wordErrorRate(reference: 'hallo welt da', hypothesis: 'hallo welt'),
          closeTo(0.333, 0.01));
    });
    test('case + punctuation insensitive', () {
      expect(
          wordErrorRate(reference: 'Hallo, Welt!', hypothesis: 'hallo welt'),
          0.0);
    });
    test('null when reference is empty', () {
      expect(wordErrorRate(reference: '', hypothesis: 'whatever'), null);
    });
    test('totally wrong hyp on N=1 ref → 1.0', () {
      expect(wordErrorRate(reference: 'eins', hypothesis: 'zwei'), 1.0);
    });
    test('S3 NOTES case: "Hä?" → "Haie" is one substitution', () {
      expect(wordErrorRate(reference: 'Hä?', hypothesis: 'Haie'), 1.0,
          reason: 'single ref word, single hyp word, mismatch -> WER = 1');
    });
  });

  group('ClassificationMetrics', () {
    test('all correct → accuracy 1.0, precision/recall/F1 1.0', () {
      final m = ClassificationMetrics.fromPairs([
        (actual: true, predicted: true),
        (actual: false, predicted: false),
        (actual: true, predicted: true),
      ]);
      expect(m.accuracy, 1.0);
      expect(m.precisionTrouble, 1.0);
      expect(m.recallTrouble, 1.0);
      expect(m.f1Trouble, 1.0);
    });

    test('all wrong → accuracy 0.0', () {
      final m = ClassificationMetrics.fromPairs([
        (actual: true, predicted: false),
        (actual: false, predicted: true),
      ]);
      expect(m.accuracy, 0.0);
    });

    test('mixed case computes correctly', () {
      // tp=2 (correctly flagged trouble), tn=1 (correctly cleared),
      // fp=1 (cleared said trouble), fn=1 (trouble said cleared).
      final m = ClassificationMetrics.fromPairs([
        (actual: true, predicted: true),
        (actual: true, predicted: true),
        (actual: false, predicted: false),
        (actual: false, predicted: true),
        (actual: true, predicted: false),
      ]);
      expect(m.accuracy, closeTo(3 / 5, 1e-9));
      expect(m.precisionTrouble, closeTo(2 / 3, 1e-9));
      expect(m.recallTrouble, closeTo(2 / 3, 1e-9));
      expect(m.f1Trouble, closeTo(2 / 3, 1e-9));
    });

    test('inverted swaps the class of interest', () {
      final m = ClassificationMetrics(tp: 5, tn: 3, fp: 2, fn: 1);
      final inv = m.inverted;
      expect(inv.tp, 3);
      expect(inv.tn, 5);
      expect(inv.fp, 1);
      expect(inv.fn, 2);
    });

    test('division-by-zero edges return null', () {
      // No positives predicted → precision undefined.
      final p = ClassificationMetrics(tp: 0, tn: 5, fp: 0, fn: 2);
      expect(p.precisionTrouble, null);
      expect(p.f1Trouble, null,
          reason: 'F1 follows precision/recall nullability');
      // No positives in ground truth → recall undefined.
      final r = ClassificationMetrics(tp: 0, tn: 5, fp: 1, fn: 0);
      expect(r.recallTrouble, null);
    });
  });

  group('latencyPercentiles', () {
    test('p50 = median, p95 = top edge for small samples', () {
      final r = latencyPercentiles([100, 200, 300, 400, 500]);
      expect(r.p50, 300, reason: 'ceil(0.50 * 5) = 3rd → 300');
      expect(r.p95, 500, reason: 'ceil(0.95 * 5) = 5th → 500');
    });
    test('empty → null', () {
      final r = latencyPercentiles(const []);
      expect(r.p50, null);
      expect(r.p95, null);
    });
    test('single sample', () {
      final r = latencyPercentiles(const [42]);
      expect(r.p50, 42);
      expect(r.p95, 42);
    });
  });
}
