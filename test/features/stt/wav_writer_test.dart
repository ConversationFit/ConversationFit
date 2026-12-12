import 'dart:typed_data';

import 'package:conversationfit/features/stt/wav_writer.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('buildPcm16WavBytes', () {
    test('writes a canonical 44-byte PCM-WAV header before the samples', () {
      final samples = [0, 1, -1, 32767, -32768];
      final bytes = buildPcm16WavBytes(samples: samples, sampleRateHz: 16000);
      // 44-byte header + 5 samples * 2 bytes
      expect(bytes.length, 44 + samples.length * 2);

      // RIFF / WAVE / fmt  / data ascii markers
      expect(String.fromCharCodes(bytes.sublist(0, 4)), 'RIFF');
      expect(String.fromCharCodes(bytes.sublist(8, 12)), 'WAVE');
      expect(String.fromCharCodes(bytes.sublist(12, 16)), 'fmt ');
      expect(String.fromCharCodes(bytes.sublist(36, 40)), 'data');
    });

    test('sets the sample rate, channels, and bit depth fields correctly',
        () {
      final samples = [0, 0, 0];
      final bytes = buildPcm16WavBytes(samples: samples, sampleRateHz: 16000);
      final view = ByteData.sublistView(Uint8List.fromList(bytes));

      expect(view.getUint16(20, Endian.little), 1, reason: 'PCM format code');
      expect(view.getUint16(22, Endian.little), 1, reason: 'mono');
      expect(view.getUint32(24, Endian.little), 16000, reason: 'sampleRate');
      expect(view.getUint32(28, Endian.little), 16000 * 2,
          reason: 'byteRate = sr * channels * bytes_per_sample');
      expect(view.getUint16(32, Endian.little), 2, reason: 'blockAlign');
      expect(view.getUint16(34, Endian.little), 16,
          reason: 'bitsPerSample');
    });

    test('declares the right RIFF and data chunk sizes', () {
      final samples = List<int>.filled(100, 0);
      final bytes = buildPcm16WavBytes(samples: samples, sampleRateHz: 16000);
      final view = ByteData.sublistView(Uint8List.fromList(bytes));

      final dataSize = view.getUint32(40, Endian.little);
      expect(dataSize, samples.length * 2);

      final riffSize = view.getUint32(4, Endian.little);
      expect(riffSize, 36 + dataSize);
    });

    test('serialises samples as little-endian signed 16-bit ints', () {
      final samples = [1, -1, 256, -256, 32767, -32768];
      final bytes = buildPcm16WavBytes(samples: samples, sampleRateHz: 16000);
      final payload = ByteData.sublistView(
          Uint8List.fromList(bytes.sublist(44)));
      for (var i = 0; i < samples.length; i++) {
        expect(payload.getInt16(i * 2, Endian.little), samples[i]);
      }
    });

    test('rejects non-mono channel counts', () {
      expect(
        () => buildPcm16WavBytes(samples: const [0], channels: 2),
        throwsArgumentError,
      );
    });

    test('empty samples produces just the 44-byte header with zero data',
        () {
      final bytes = buildPcm16WavBytes(samples: const []);
      expect(bytes.length, 44);
      final view = ByteData.sublistView(Uint8List.fromList(bytes));
      expect(view.getUint32(40, Endian.little), 0, reason: 'data chunk size');
    });
  });
}
