import 'dart:math' as math;
import 'dart:typed_data';

import 'package:conversationfit/features/analysis/spectrum.dart';

/// Deterministic synthetic signals for the analysis tests.
Float32List whiteNoise(int samples, double amplitude, int seed) {
  final rng = math.Random(seed);
  final out = Float32List(samples);
  for (var i = 0; i < samples; i++) {
    out[i] = (rng.nextDouble() * 2 - 1) * amplitude;
  }
  return out;
}

Float32List tone(int samples, double freqHz, double amp) {
  final out = Float32List(samples);
  final w = 2 * math.pi * freqHz / analysisSampleRateHz;
  for (var i = 0; i < samples; i++) {
    out[i] = amp * math.sin(w * i);
  }
  return out;
}

/// Smoothed broadband noise (about -22 dBFS RMS).
Float32List broadbandClip({double seconds = 1.0, int seed = 23}) {
  final n = (analysisSampleRateHz * seconds).round();
  final white = whiteNoise(n, 0.22, seed);
  final smoothed = Float32List(n);
  const alpha = 0.6;
  smoothed[0] = white[0];
  for (var i = 1; i < n; i++) {
    smoothed[i] = alpha * white[i] + (1 - alpha) * smoothed[i - 1];
  }
  return smoothed;
}

/// Quiet room: very low-level white noise (about -51 dBFS RMS).
Float32List quietClip({double seconds = 1.0, int seed = 11}) =>
    whiteNoise((analysisSampleRateHz * seconds).round(), 0.005, seed);

/// Tone-in-noise clip at a ground-truth SNR: tone RMS is fixed and noise RMS
/// is derived from the target SNR.
Float32List signalAtSnrDb({
  required double snrDb,
  required double toneFreqHz,
  double seconds = 1.0,
  double toneAmp = 0.3,
  int seed = 71,
}) {
  final n = (analysisSampleRateHz * seconds).round();
  final t = tone(n, toneFreqHz, toneAmp);
  final toneRms = toneAmp / math.sqrt2;
  final noiseRms = toneRms / math.pow(10.0, snrDb / 20.0);
  final noiseAmp = noiseRms * math.sqrt(3.0);
  final noise = whiteNoise(n, noiseAmp, seed);
  final out = Float32List(n);
  for (var i = 0; i < n; i++) {
    out[i] = t[i] + noise[i];
  }
  return out;
}
