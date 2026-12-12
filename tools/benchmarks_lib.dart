// Shared scoring library for the benchmark harness. Pure Dart,
// no Flutter or platform dependencies — testable from `flutter test`
// against synthetic inputs. The CLI script `tools/run_benchmarks.dart`
// imports these to score on-device runs.

/// Schema version baked into both benchmark JSON files. Bumped when
/// fields are renamed or scoring changes meaning.
const String benchmarksSchemaVersion = '1';

/// Word Error Rate as (substitutions + insertions + deletions) / N
/// where N is the reference word count. Tokenisation: lowercase, strip
/// punctuation, split on whitespace.
///
/// Returns `null` iff the reference is empty (WER undefined). Returns
/// 0.0 when reference and hypothesis are identical. Maximum unbounded:
/// if hypothesis is many times longer than reference, WER can exceed 1.
double? wordErrorRate({
  required String reference,
  required String hypothesis,
}) {
  final ref = _tokenize(reference);
  final hyp = _tokenize(hypothesis);
  if (ref.isEmpty) return null;
  final dist = _levenshtein(ref, hyp);
  return dist / ref.length;
}

List<String> _tokenize(String s) {
  return s
      .toLowerCase()
      .replaceAll(RegExp(r'[^a-zäöüß0-9\s]'), ' ')
      .split(RegExp(r'\s+'))
      .where((t) => t.isNotEmpty)
      .toList();
}

int _levenshtein(List<String> a, List<String> b) {
  if (a.isEmpty) return b.length;
  if (b.isEmpty) return a.length;
  final n = a.length;
  final m = b.length;
  final dp = List.generate(n + 1, (_) => List<int>.filled(m + 1, 0));
  for (var i = 0; i <= n; i++) {
    dp[i][0] = i;
  }
  for (var j = 0; j <= m; j++) {
    dp[0][j] = j;
  }
  for (var i = 1; i <= n; i++) {
    for (var j = 1; j <= m; j++) {
      if (a[i - 1] == b[j - 1]) {
        dp[i][j] = dp[i - 1][j - 1];
      } else {
        final del = dp[i - 1][j];
        final ins = dp[i][j - 1];
        final sub = dp[i - 1][j - 1];
        dp[i][j] = 1 +
            (del < ins ? (del < sub ? del : sub) : (ins < sub ? ins : sub));
      }
    }
  }
  return dp[n][m];
}

/// Per-class classification metrics over the `trouble: true` class.
class ClassificationMetrics {
  final int tp;
  final int tn;
  final int fp;
  final int fn;

  const ClassificationMetrics({
    required this.tp,
    required this.tn,
    required this.fp,
    required this.fn,
  });

  int get total => tp + tn + fp + fn;

  /// (TP + TN) / total. Returns null when total is zero.
  double? get accuracy {
    if (total == 0) return null;
    return (tp + tn) / total;
  }

  /// TP / (TP + FP). Returns null when no positives predicted.
  double? get precisionTrouble {
    final denom = tp + fp;
    if (denom == 0) return null;
    return tp / denom;
  }

  /// TP / (TP + FN). Returns null when no positives in ground truth.
  double? get recallTrouble {
    final denom = tp + fn;
    if (denom == 0) return null;
    return tp / denom;
  }

  /// 2 * precision * recall / (precision + recall). Returns null when
  /// either factor is null or both are zero.
  double? get f1Trouble {
    final p = precisionTrouble;
    final r = recallTrouble;
    if (p == null || r == null) return null;
    if (p + r == 0) return null;
    return 2 * p * r / (p + r);
  }

  /// Metrics for the opposite class (trouble == false) — TN swaps with
  /// TP, FN swaps with FP. Useful for per-class reporting.
  ClassificationMetrics get inverted => ClassificationMetrics(
        tp: tn,
        tn: tp,
        fp: fn,
        fn: fp,
      );

  static ClassificationMetrics fromPairs(
      List<({bool actual, bool predicted})> pairs) {
    var tp = 0, tn = 0, fp = 0, fn = 0;
    for (final p in pairs) {
      if (p.actual && p.predicted) tp++;
      if (!p.actual && !p.predicted) tn++;
      if (!p.actual && p.predicted) fp++;
      if (p.actual && !p.predicted) fn++;
    }
    return ClassificationMetrics(tp: tp, tn: tn, fp: fp, fn: fn);
  }
}

/// p50 and p95 over a list of integer latencies. Returns nulls when
/// the input is empty. Linear interpolation is intentionally avoided —
/// nearest-rank (R = ceil(p · N), 1-indexed) is good enough here
/// and surprises no reader of the benchmark numbers.
({int? p50, int? p95}) latencyPercentiles(List<int> latenciesMs) {
  if (latenciesMs.isEmpty) return (p50: null, p95: null);
  final sorted = [...latenciesMs]..sort();
  int rank(double p) =>
      (p * sorted.length).ceil().clamp(1, sorted.length) - 1;
  return (p50: sorted[rank(0.50)], p95: sorted[rank(0.95)]);
}
