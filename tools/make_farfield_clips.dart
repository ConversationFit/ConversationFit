// Far-field benchmark generator. Pure Dart entry point, no Flutter runtime.
//
// Usage from repo root:
//   bash tools/fetch_benchmark_clips.sh
//   flutter pub get
//   dart run tools/make_farfield_clips.dart
//   dart run tools/make_farfield_clips.dart --out benchmarks/farfield
//
// ## Why this exists
//
// This derives far-field conditions from public close-mic clips, so WER
// remains measurable against a known reference. The chain applies:
//
//   1. reverb      convolution with a synthetic exponentially-decaying room
//                  impulse response
//   2. noise       additive pink noise at a target SNR, plus 50 Hz mains hum
//   3. attenuation scaled to the target p95 frame level
//   4. dead air    noise-only padding at each end
//
// The PRNG is seeded per clip and condition using a stable hash. Output also
// depends on the source audio and the tools used to prepare and generate it.
// See benchmarks/farfield/README.md.

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:conversationfit/features/stt/wav_writer.dart';

const int sampleRateHz = 16000;

/// Conditions swept. `rt60` is the reverberation time in seconds, `snrDb` the
/// speech-to-noise ratio of the mixed result. `mild` and `hard` bracket
/// `room` so a change can be evaluated across difficulty levels.
const List<({String tag, double rt60, double snrDb})> conditions = [
  (tag: 'mild', rt60: 0.30, snrDb: 16.0),
  (tag: 'room', rt60: 0.45, snrDb: 10.0),
  (tag: 'hard', rt60: 0.65, snrDb: 6.0),
];

/// Target p95 frame level for the generated clips.
const double targetP95Dbfs = -41.0;

/// Dead air added at each end.
const double padSeconds = 12.0;

void main(List<String> args) {
  final outDir = _argValue(args, '--out') ?? 'benchmarks/farfield';
  final srcDir = _argValue(args, '--clips') ?? 'benchmarks/clips';

  final manifestFile = File('$srcDir/manifest.json');
  if (!manifestFile.existsSync()) {
    stderr.writeln('missing $srcDir/manifest.json, run '
        'tools/fetch_benchmark_clips.sh first');
    exit(2);
  }
  final source =
      jsonDecode(manifestFile.readAsStringSync()) as Map<String, dynamic>;
  final clips = (source['clips'] as List).cast<Map<String, dynamic>>();

  Directory(outDir).createSync(recursive: true);

  final rows = <Map<String, dynamic>>[];
  for (final clip in clips) {
    // Only the studio-clean reads are usable as a far-field source: the
    // `phone` and `restaurant` clips already carry a channel, and stacking
    // two rooms on top of each other models nothing real.
    if (clip['channel'] != 'quiet_room') continue;

    final clean = _readPcm16MonoWav(
      File('$srcDir/${clip['path']}').readAsBytesSync(),
    );
    for (final condition in conditions) {
      // Seeded per (clip, condition) so adding a clip cannot change the
      // noise of an existing one. `_stableSeed`, not `.hashCode`: see its
      // doc comment for why.
      final rng = math.Random(_stableSeed('${clip['id']}:${condition.tag}'));
      final out = _simulate(clean, condition.rt60, condition.snrDb, rng);
      final name = '${clip['id']}_${condition.tag}.wav';
      File('$outDir/$name').writeAsBytesSync(
        buildPcm16WavBytes(samples: _toPcm16(out), sampleRateHz: sampleRateHz),
      );
      rows.add({
        'file': name,
        'clip': clip['id'],
        'condition': condition.tag,
        'reference': clip['reference'],
        'rt60_s': condition.rt60,
        'snr_db': condition.snrDb,
        'p95_dbfs': double.parse(_p95Dbfs(out).toStringAsFixed(1)),
        'derived_from': clip['path'],
        'license': clip['license'],
      });
      stdout.writeln('$name  p95=${_p95Dbfs(out).toStringAsFixed(1)} dBFS  '
          'rt60=${condition.rt60}  snr=${condition.snrDb}');
    }
  }

  File('$outDir/manifest.json').writeAsStringSync(
    '${const JsonEncoder.withIndent('  ').convert({
          'schema_version': '1',
          'description':
              'Synthetic far-field derivations of the public quiet_room QA '
                  'clips. Regenerate with '
                  '`dart run tools/make_farfield_clips.dart`.',
          'generator': 'tools/make_farfield_clips.dart',
          'target_p95_dbfs': targetP95Dbfs,
          'pad_seconds': padSeconds,
          'clips': rows,
        })}\n',
  );
  stdout.writeln('\n${rows.length} clips -> $outDir');
}

String? _argValue(List<String> args, String flag) {
  final i = args.indexOf(flag);
  return i >= 0 && i + 1 < args.length ? args[i + 1] : null;
}

/// Stable FNV-1a 32-bit hash of [key], used to seed the PRNG above.
///
/// Unlike `String.hashCode`, this hash preserves seed values across SDK
/// versions (same reasoning as `DifficultyTrainer.datasetFingerprint` in
/// `lib/features/learning/difficulty_trainer.dart`).
int _stableSeed(String key) {
  const fnvPrime = 0x01000193;
  var h = 0x811c9dc5;
  for (final c in key.codeUnits) {
    h = ((h ^ c) * fnvPrime) & 0xffffffff;
  }
  return h;
}

/// The full degradation chain for one clip.
Float64List _simulate(
  Float64List clean,
  double rt60,
  double snrDb,
  math.Random rng,
) {
  final wet = _convolve(clean, _syntheticRir(rt60, rng));

  final pad = (padSeconds * sampleRateHz).round();
  final body = Float64List(wet.length + 2 * pad);
  body.setRange(pad, pad + wet.length, wet);

  final speechRms = _rms(wet);
  final noise = _pinkNoise(body.length, rng);
  final noiseGain = (speechRms / math.pow(10, snrDb / 20)) / _rms(noise);
  final humAmplitude = 0.15 * noiseGain * _peak(noise);
  for (var i = 0; i < body.length; i++) {
    final hum = humAmplitude * math.sin(2 * math.pi * 50 * i / sampleRateHz);
    body[i] += noise[i] * noiseGain + hum;
  }

  final gain = math.pow(10, (targetP95Dbfs - _p95Dbfs(body)) / 20).toDouble();
  for (var i = 0; i < body.length; i++) {
    body[i] *= gain;
  }
  return body;
}

/// Exponentially decaying gaussian tail with a direct path in front of it.
/// A cheap stand-in for a room: the point is a plausible smearing of speech
/// over tens of milliseconds, not acoustic fidelity to a specific room.
Float64List _syntheticRir(double rt60, math.Random rng) {
  final n = (rt60 * sampleRateHz).round();
  final rir = Float64List(n);
  var energy = 0.0;
  for (var i = 0; i < n; i++) {
    final t = i / sampleRateHz;
    var v = _gaussian(rng) * math.exp(-6.9078 * t / rt60);
    // Early reflections are sparser than the diffuse tail; suppressing the
    // first 4 ms keeps the direct path from being buried in its own echo.
    if (i < 0.004 * sampleRateHz) v *= 0.2;
    rir[i] = v;
    energy += v * v;
  }
  final norm = math.sqrt(energy);
  for (var i = 0; i < n; i++) {
    rir[i] /= norm;
  }
  rir[0] += 0.35; // direct path
  return rir;
}

/// Direct convolution, truncated to the input length.
///
/// Deliberately not an FFT: this is a one-off generator run by hand, the
/// clips are ~10 s, and a transparent O(n*m) loop is easier to audit than a
/// hand-rolled radix-2 transform that nothing else in the repo would use.
Float64List _convolve(Float64List x, Float64List h) {
  final out = Float64List(x.length);
  for (var i = 0; i < x.length; i++) {
    final xi = x[i];
    if (xi == 0.0) continue;
    final limit = math.min(h.length, x.length - i);
    for (var j = 0; j < limit; j++) {
      out[i + j] += xi * h[j];
    }
  }
  return out;
}

/// 1/f noise by summing octave-spaced random walks (Voss-McCartney), which
/// needs no FFT and is stable enough for a noise bed.
Float64List _pinkNoise(int n, math.Random rng) {
  const rows = 12;
  final values = List<double>.filled(rows, 0.0);
  for (var r = 0; r < rows; r++) {
    values[r] = _gaussian(rng);
  }
  final out = Float64List(n);
  var running = values.fold<double>(0.0, (a, b) => a + b);
  for (var i = 0; i < n; i++) {
    // Row r is refreshed every 2^r samples: the low rows carry the fast
    // component, the high rows the slow one, and the sum is 1/f.
    var counter = i;
    for (var r = 0; r < rows; r++) {
      if (counter & 1 == 1) break;
      running -= values[r];
      values[r] = _gaussian(rng);
      running += values[r];
      counter >>= 1;
    }
    out[i] = running / rows;
  }
  return out;
}

double _gaussian(math.Random rng) {
  // Box-Muller. nextDouble() is in [0,1); guard the log against exactly 0.
  final u1 = 1.0 - rng.nextDouble();
  final u2 = rng.nextDouble();
  return math.sqrt(-2.0 * math.log(u1)) * math.cos(2 * math.pi * u2);
}

double _rms(Float64List x) {
  var sum = 0.0;
  for (final v in x) {
    sum += v * v;
  }
  return math.sqrt(sum / x.length) + 1e-12;
}

double _peak(Float64List x) {
  var peak = 0.0;
  for (final v in x) {
    if (v.abs() > peak) peak = v.abs();
  }
  return peak;
}

/// 95th percentile of 25 ms frame levels, the statistic the target level
/// is expressed in.
double _p95Dbfs(Float64List x) {
  const win = 400;
  final frames = x.length ~/ win;
  if (frames == 0) return -120.0;
  final levels = <double>[];
  for (var f = 0; f < frames; f++) {
    var sum = 0.0;
    for (var i = f * win; i < (f + 1) * win; i++) {
      sum += x[i] * x[i];
    }
    levels.add(20 * math.log(math.sqrt(sum / win) + 1e-12) / math.ln10);
  }
  levels.sort();
  return levels[math.min(levels.length - 1, (0.95 * levels.length).floor())];
}

Int16List _toPcm16(Float64List x) {
  final out = Int16List(x.length);
  for (var i = 0; i < x.length; i++) {
    out[i] = (x[i].clamp(-1.0, 1.0) * 32767).round();
  }
  return out;
}

/// Minimal 16-bit PCM WAV reader. `readPcm16MonoWav` in the app's
/// speech-region detector would do, but that library imports
/// `flutter_onnxruntime`, which a pure-Dart tool cannot load.
Float64List _readPcm16MonoWav(Uint8List bytes) {
  final data = ByteData.sublistView(bytes);
  if (bytes.length < 44 ||
      String.fromCharCodes(bytes.sublist(0, 4)) != 'RIFF' ||
      String.fromCharCodes(bytes.sublist(8, 12)) != 'WAVE') {
    throw const FormatException('not a RIFF/WAVE file');
  }

  var channels = 1;
  var rate = sampleRateHz;
  var bits = 16;
  var offset = 12;
  while (offset + 8 <= bytes.length) {
    final id = String.fromCharCodes(bytes.sublist(offset, offset + 4));
    final size = data.getUint32(offset + 4, Endian.little);
    final body = offset + 8;
    if (id == 'fmt ') {
      channels = data.getUint16(body + 2, Endian.little);
      rate = data.getUint32(body + 4, Endian.little);
      bits = data.getUint16(body + 14, Endian.little);
    } else if (id == 'data') {
      if (bits != 16) {
        throw FormatException('expected 16-bit PCM, got $bits-bit');
      }
      if (rate != sampleRateHz) {
        throw FormatException('expected ${sampleRateHz}Hz, got ${rate}Hz');
      }
      final frames = size ~/ (2 * channels);
      final out = Float64List(frames);
      for (var i = 0; i < frames; i++) {
        var acc = 0.0;
        for (var c = 0; c < channels; c++) {
          acc += data.getInt16(body + 2 * (i * channels + c), Endian.little);
        }
        out[i] = acc / channels / 32768.0;
      }
      return out;
    }
    offset = body + size + (size.isOdd ? 1 : 0);
  }
  throw const FormatException('no data chunk');
}
