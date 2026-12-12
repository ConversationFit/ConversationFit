import 'dart:math' as math;

import 'spectrum.dart';

/// Deficit-analysis band plan:
/// 8 logarithmically equal bands spanning 125–8000 Hz, edges 125·2^(0.75k).
/// This plan feeds `freq_summary`.
final List<double> deficitBandEdgesHz = List<double>.generate(
  9,
  (k) => 125.0 * math.pow(2.0, 0.75 * k).toDouble(),
);

/// Window size for the deficit-SNR spectral pass. The narrowest band
/// (125–210 Hz) spans only ~3 bins at a 512-sample window, too few for
/// peak/median contrast, so the deficit path runs its own
/// higher-resolution pass (bin width 7.8 Hz → ≥11 bins in every band).
const int deficitWindowSize = 2048;

/// Per-band SNR estimate in dB, an 8-vector aligned to
/// [deficitBandEdgesHz]: the band's peak magnitude over its median
/// magnitude (the noise floor), each taken as the median across frames:
///   snr[b] = 20·log10( median_frames(peak_in_band_b)
///                    / median_frames(median_in_band_b) )
/// A single pass over each frame's spectrum dispatches every bin to its
/// band's accumulators; no per-band re-scan.
List<double> bandSnrDb(
  List<List<double>> magnitudes, {
  int sampleRate = analysisSampleRateHz,
}) {
  final bandCount = deficitBandEdgesHz.length - 1;
  final peaksPerBand = List.generate(bandCount, (_) => <double>[]);
  final mediansPerBand = List.generate(bandCount, (_) => <double>[]);
  final inBand = List.generate(bandCount, (_) => <double>[]);

  for (final mags in magnitudes) {
    if (mags.length < 2) continue;
    final window = (mags.length - 1) * 2;
    final binHz = sampleRate / window;
    for (final band in inBand) {
      band.clear();
    }
    var band = 0;
    for (var i = 0; i < mags.length; i++) {
      final freq = i * binHz;
      if (freq < deficitBandEdgesHz.first) continue;
      while (band < bandCount && freq >= deficitBandEdgesHz[band + 1]) {
        band++;
      }
      if (band >= bandCount) break;
      inBand[band].add(i.toDouble());
    }
    for (var b = 0; b < bandCount; b++) {
      final binIdx = inBand[b];
      if (binIdx.isEmpty) continue;
      var peak = 0.0;
      var peakIdx = -1;
      for (final idx in binIdx) {
        final m = mags[idx.toInt()];
        if (m > peak) {
          peak = m;
          peakIdx = idx.toInt();
        }
      }
      // Noise median excludes the peak's ±2-bin mainlobe neighbourhood so
      // narrow bands read the noise floor, not the tone's own window skirt
      // (paired with the Hann taper of the deficit pass).
      final noiseBins = <double>[];
      for (final idx in binIdx) {
        if ((idx.toInt() - peakIdx).abs() <= 2) continue;
        noiseBins.add(mags[idx.toInt()]);
      }
      if (noiseBins.isEmpty) continue;
      noiseBins.sort();
      final median = noiseBins[noiseBins.length ~/ 2];
      if (peak <= 0 || median <= 0) continue;
      peaksPerBand[b].add(peak);
      mediansPerBand[b].add(median);
    }
  }

  double medianOf(List<double> xs) {
    xs.sort();
    return xs[xs.length ~/ 2];
  }

  return List<double>.generate(bandCount, (b) {
    if (peaksPerBand[b].isEmpty || mediansPerBand[b].isEmpty) {
      return double.negativeInfinity;
    }
    final peakMed = medianOf(peaksPerBand[b]);
    final medMed = medianOf(mediansPerBand[b]);
    if (peakMed <= 0 || medMed <= 0) return double.negativeInfinity;
    return 20.0 * math.log(peakMed / medMed) / math.ln10;
  });
}
