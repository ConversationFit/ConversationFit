import 'dart:math' as math;
import 'dart:typed_data';

import 'package:fftea/fftea.dart';

/// Analysis-path audio format, matching the capture pipeline.
const int analysisSampleRateHz = 16000;
const int analysisWindowSize = 512;

/// Magnitude spectra of consecutive non-overlapping 512-sample frames.
///
/// One FFT pass per snippet and resolution, shared by every consumer of
/// that resolution.
/// [hann] applies a Hann window per frame, required by the narrow deficit
/// bands, where rectangular-window leakage otherwise dominates the in-band
/// noise median.
List<List<double>> perFrameMagnitudes(
  Float32List pcm, {
  int window = analysisWindowSize,
  bool hann = false,
}) {
  final fft = FFT(window);
  final out = <List<double>>[];
  final frame = Float64List(window);
  Float64List? taper;
  if (hann) {
    taper = Float64List(window);
    for (var i = 0; i < window; i++) {
      taper[i] = 0.5 * (1 - math.cos(2 * math.pi * i / (window - 1)));
    }
  }
  for (var offset = 0; offset + window <= pcm.length; offset += window) {
    for (var i = 0; i < window; i++) {
      frame[i] = taper == null ? pcm[offset + i] : pcm[offset + i] * taper[i];
    }
    // realFft returns the full N-length spectrum incl. the conjugate
    // mirror; keep only the physical half (N/2+1 bins) so downstream
    // bin→frequency mapping is unambiguous.
    final spec = fft.realFft(frame).discardConjugates();
    final mags = List<double>.filled(spec.length, 0);
    for (var i = 0; i < spec.length; i++) {
      final c = spec[i];
      mags[i] = math.sqrt(c.x * c.x + c.y * c.y);
    }
    out.add(mags);
  }
  return out;
}

/// Floor of [rmsDbfs], well below the 16-bit noise floor (about -96 dBFS),
/// so digital silence still yields a finite, JSON-safe number.
const double minRmsDbfs = -120;

/// RMS level in dBFS over the snippet, floored at [minRmsDbfs].
double rmsDbfs(Float32List pcm) {
  if (pcm.isEmpty) return minRmsDbfs;
  var sumSq = 0.0;
  for (final v in pcm) {
    sumSq += v * v;
  }
  final rms = math.sqrt(sumSq / pcm.length);
  if (rms <= 0) return minRmsDbfs;
  return math.max(minRmsDbfs, 20 * math.log(rms) / math.ln10);
}
