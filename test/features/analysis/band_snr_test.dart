import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';

import 'package:conversationfit/features/analysis/band_snr.dart';
import 'package:conversationfit/features/analysis/spectrum.dart';

import 'test_signals.dart';

void main() {
  group('spectrum', () {
    test('magnitude spectrum peaks at the 1 kHz bin (±2)', () {
      final pcm = tone(analysisWindowSize, 1000, 0.5);
      final mags = perFrameMagnitudes(pcm).single;
      final binHz = analysisSampleRateHz / analysisWindowSize;
      final expectedBin = (1000 / binHz).round();
      var peakBin = 0;
      var peakMag = 0.0;
      for (var i = 1; i < mags.length; i++) {
        if (mags[i] > peakMag) {
          peakMag = mags[i];
          peakBin = i;
        }
      }
      expect((peakBin - expectedBin).abs(), lessThanOrEqualTo(2));
    });

    test('frame count matches non-overlapping window division', () {
      final pcm = whiteNoise(analysisSampleRateHz, 0.1, 3); // 1 s
      expect(perFrameMagnitudes(pcm).length,
          analysisSampleRateHz ~/ analysisWindowSize);
    });
  });

  group('deficit band plan', () {
    test('8 log-spaced bands with pinned edges 125..8000 Hz', () {
      expect(deficitBandEdgesHz, hasLength(9));
      expect(deficitBandEdgesHz.first, closeTo(125.0, 1e-9));
      expect(deficitBandEdgesHz.last, closeTo(8000.0, 1e-6));
      expect(deficitBandEdgesHz[4], closeTo(1000.0, 1e-6));
      for (var k = 0; k < 8; k++) {
        expect(deficitBandEdgesHz[k + 1] / deficitBandEdgesHz[k],
            closeTo(math.pow(2, 0.75).toDouble(), 1e-9));
      }
    });
  });

  group('8-band SNR', () {
    // One anchor set per band: an in-band tone (geometric band centre)
    // mixed with white noise at ground-truth SNR 25 / 15 / 5 dB. Within
    // each band the reported component must be strictly monotonic
    // (ordering semantics; the ~25 dB sensitivity offset is documented).
    for (var band = 0; band < 8; band++) {
      test('band $band strictly ordered at 25/15/5 dB anchors', () {
        final centre = math.sqrt(
            deficitBandEdgesHz[band] * deficitBandEdgesHz[band + 1]);
        final values = <double>[];
        for (final snr in [25.0, 15.0, 5.0]) {
          final pcm = signalAtSnrDb(snrDb: snr, toneFreqHz: centre);
          final vec =
              bandSnrDb(perFrameMagnitudes(pcm, window: deficitWindowSize, hann: true));
          expect(vec, hasLength(8));
          values.add(vec[band]);
        }
        expect(values[0], greaterThan(values[1]),
            reason: 'band $band: 25 dB anchor must beat 15 dB');
        expect(values[1], greaterThan(values[2]),
            reason: 'band $band: 15 dB anchor must beat 5 dB');
      });
    }

    test('returns -infinity per band for silence', () {
      final vec = bandSnrDb(perFrameMagnitudes(whiteNoise(8192, 0.0, 1),
          window: deficitWindowSize, hann: true));
      expect(vec, everyElement(double.negativeInfinity));
    });
  });
}
