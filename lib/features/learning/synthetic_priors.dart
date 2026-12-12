import 'dart:math' as math;

import '../analysis/noise_level.dart';
import 'difficulty_model.dart';

/// Deterministic synthetic bootstrap data for the difficulty model, using
/// hand-set priors linking noise levels and low speech-band
/// SNR to comprehension difficulty. Real labelled events fine-tune the
/// same model as they accumulate in the metadata store.
///
/// Priors (documented, hand-set):
/// - Base difficulty propensity per noise level:
///   loud 0.55 · moderate 0.35 · quiet 0.15.
/// - Speech-critical bands are 2..5 (354–2828 Hz). Their mean SNR shifts
///   the propensity by up to ±0.35: fully "hard" at ≤ 10 dB, fully "easy"
///   at ≥ 40 dB (linear in between).
class SyntheticPriors {
  final math.Random _rng;
  SyntheticPriors(int seed) : _rng = math.Random(seed);

  static const Map<NoiseLevel, double> _base = {
    NoiseLevel.loud: 0.55,
    NoiseLevel.moderate: 0.35,
    NoiseLevel.quiet: 0.15,
  };

  /// Propensity implied by the priors for (level, freq_summary).
  static double propensity(NoiseLevel level, List<double> freqSummaryDb) {
    var speech = 0.0;
    for (var b = 2; b <= 5; b++) {
      speech += freqSummaryDb[b];
    }
    speech /= 4;
    final hardness = 1 - ((speech - 10) / 30).clamp(0.0, 1.0);
    return (_base[level]! + 0.35 * (hardness - 0.5) * 2).clamp(0.02, 0.98);
  }

  /// One labelled sample: features + a Bernoulli draw of the prior.
  (List<double>, bool) sample() {
    final level = NoiseLevel.values[_rng.nextInt(NoiseLevel.values.length)];
    final snr = List<double>.generate(8, (_) => 5 + 45 * _rng.nextDouble());
    final label = _rng.nextDouble() < propensity(level, snr);
    return (difficultyFeatures(level, snr), label);
  }

  List<(List<double>, bool)> batch(int n) =>
      List.generate(n, (_) => sample());
}
