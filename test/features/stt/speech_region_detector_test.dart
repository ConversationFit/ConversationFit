import 'dart:typed_data';

import 'package:conversationfit/features/stt/speech_region_detector.dart';
import 'package:conversationfit/features/stt/wav_writer.dart';
import 'package:flutter_test/flutter_test.dart';

/// Pure-logic host tests for the ONNX-free parts of the Silero speech-region
/// detector: the 16-bit PCM WAV reader and the probability → region
/// post-processing. The Silero ONNX inference itself needs the native
/// runtime and is verified on the device, not here (see [SileroSpeechRegionDetector]'s doc).

/// Splices an extra RIFF sub-chunk (id + payload, word-aligned) into [base]
/// immediately after its `fmt ` chunk, fixing the RIFF size — so the reader
/// must skip it to reach `data`. `buildPcm16WavBytes` emits a canonical
/// 44-byte header, so the `fmt ` chunk always ends at byte 36.
Uint8List withChunkAfterFmt(Uint8List base, String id, List<int> payload) {
  const fmtEnd = 36; // 12 (RIFF/WAVE) + 8 (fmt hdr) + 16 (fmt body)
  final pad = payload.length.isOdd ? 1 : 0;
  final chunk = BytesBuilder()
    ..add(id.codeUnits)
    ..add((ByteData(4)..setUint32(0, payload.length, Endian.little))
        .buffer
        .asUint8List())
    ..add(payload)
    ..add(List<int>.filled(pad, 0));
  final chunkBytes = chunk.toBytes();

  final out = BytesBuilder()
    ..add(base.sublist(0, fmtEnd))
    ..add(chunkBytes)
    ..add(base.sublist(fmtEnd));
  final result = out.toBytes();

  // Patch the RIFF size field (bytes 4..8) to cover the inserted chunk.
  final oldRiff = ByteData.sublistView(base).getUint32(4, Endian.little);
  ByteData.sublistView(result)
      .setUint32(4, oldRiff + chunkBytes.length, Endian.little);
  return result;
}

/// Builds a probability list: `count` windows all at [value].
List<double> flat(int count, double value) =>
    List<double>.filled(count, value);

void main() {
  group('readPcm16MonoWav', () {
    test('round-trips buildPcm16WavBytes (mono, normalised to [-1, 1])', () {
      const samples = [0, 16384, -16384, 32767, -32768, 8000, -8000];
      final bytes = buildPcm16WavBytes(samples: samples, sampleRateHz: 16000);

      final pcm = readPcm16MonoWav(bytes);

      expect(pcm.sampleRate, 16000);
      expect(pcm.samples.length, samples.length);
      for (var i = 0; i < samples.length; i++) {
        expect(pcm.samples[i], closeTo(samples[i] / 32768.0, 1e-4),
            reason: 'sample $i');
      }
      // Full-scale endpoints land exactly where expected.
      expect(pcm.samples[4], closeTo(-1.0, 1e-6));
    });

    test('skips an intervening (odd-length, padded) LIST chunk', () {
      const samples = [100, -100, 200, -200];
      final base = buildPcm16WavBytes(samples: samples, sampleRateHz: 16000);
      // A 3-byte LIST payload forces the word-alignment pad-byte path.
      final withList = withChunkAfterFmt(base, 'LIST', const [1, 2, 3]);

      final pcm = readPcm16MonoWav(withList);

      expect(pcm.sampleRate, 16000);
      expect(pcm.samples.length, samples.length,
          reason: 'the data chunk is still found past the skipped LIST chunk');
      for (var i = 0; i < samples.length; i++) {
        expect(pcm.samples[i], closeTo(samples[i] / 32768.0, 1e-4));
      }
    });

    test('rejects a non-WAVE file', () {
      expect(() => readPcm16MonoWav(Uint8List.fromList('not a wav!!!!'.codeUnits)),
          throwsFormatException);
    });
  });

  group('regionsFromProbabilities', () {
    // Defaults: 16 kHz, 512-sample windows. minSpeech 250 ms ≈ 8 windows,
    // minSilence 100 ms ≈ 3.1 windows, pad 30 ms = 480 samples.

    test('no speech ⇒ no regions', () {
      expect(regionsFromProbabilities(flat(40, 0.0)), isEmpty);
      expect(regionsFromProbabilities(const []), isEmpty);
    });

    test('one clear speech block ⇒ one padded region', () {
      // windows 0..9 silence, 10..25 speech, 26..39 silence.
      final probs = <double>[
        ...flat(10, 0.0),
        ...flat(16, 0.9),
        ...flat(14, 0.0),
      ];

      final regions = regionsFromProbabilities(probs);

      expect(regions, hasLength(1));
      // Raw [5120, 13312] samples, padded ±480 → [4640, 13792] → [290ms, 862ms].
      expect(regions.single.start, const Duration(milliseconds: 290));
      expect(regions.single.end, const Duration(milliseconds: 862));
    });

    test('a speech block shorter than min-speech is dropped as a blip', () {
      // Only 4 windows (~128 ms) of speech — below the 250 ms floor.
      final probs = <double>[
        ...flat(10, 0.0),
        ...flat(4, 0.9),
        ...flat(20, 0.0),
      ];
      expect(regionsFromProbabilities(probs), isEmpty);
    });

    test('a brief mid-utterance dip (short silence / hysteresis) does not split',
        () {
      // One window at 0.0 (< min-silence) and one at 0.4 (between the 0.35 end
      // and 0.5 start thresholds) must NOT end the region.
      final probs = <double>[
        ...flat(10, 0.0),
        ...flat(10, 0.9),
        0.0, // single-window dip: 512 samples < 1600-sample min-silence
        0.4, // ambiguous: below start, above end → region stays open
        ...flat(10, 0.9),
        ...flat(10, 0.0),
      ];

      final regions = regionsFromProbabilities(probs);
      expect(regions, hasLength(1),
          reason: 'the brief dip is absorbed, not treated as an utterance end');
    });

    test('two well-separated blocks ⇒ two regions', () {
      final probs = <double>[
        ...flat(5, 0.0),
        ...flat(12, 0.9), // block 1
        ...flat(15, 0.0), // long silence (> min-silence, > 2*pad)
        ...flat(12, 0.9), // block 2
        ...flat(5, 0.0),
      ];

      final regions = regionsFromProbabilities(probs);
      expect(regions, hasLength(2));
      expect(regions[0].end, lessThan(regions[1].start),
          reason: 'padded regions stay disjoint across a long silence');
    });
  });
}
