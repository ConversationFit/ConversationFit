import 'dart:io';
import 'dart:typed_data';

import 'package:conversationfit/features/nuis/snippet_encoder.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// Host-side coverage for the NUI-audio encoder seam.
/// The platform AAC channel is faked with the test binary messenger so both
/// the success (M4A) and the fallback (WAV) branches run without a device.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel(AacMethodChannelEncoder.channelName);
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late Directory tempDir;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('snippet_encoder_test');
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  group('AacMethodChannelEncoder', () {
    test('success path returns the .m4a path and aac-64k-mono, forwarding args',
        () async {
      MethodCall? captured;
      messenger.setMockMethodCallHandler(channel, (call) async {
        captured = call;
        return true;
      });

      final outBase = '${tempDir.path}/NUI';
      final result = await AacMethodChannelEncoder().encodeToFile(
        samples: const [0, 1, -1, 32767, -32768],
        sampleRateHz: 16000,
        outPathWithoutExtension: outBase,
      );

      expect(result.path, '$outBase.m4a');
      expect(result.format, EncodeResult.formatAac);
      expect(result.format, 'aac-64k-mono');
      // No WAV is written when the platform encoder succeeds.
      expect(File('$outBase.wav').existsSync(), isFalse);

      expect(captured, isNotNull);
      expect(captured!.method, 'encodePcm16ToM4a');
      final args = captured!.arguments as Map;
      expect(args['pcm'], isA<Uint8List>());
      expect((args['pcm'] as Uint8List).length, 5 * 2,
          reason: '5 PCM16 samples => 10 LE bytes');
      expect(args['sampleRateHz'], 16000);
      expect(args['bitRateBps'], 64000);
      expect(args['outPath'], '$outBase.m4a');
    });

    test('PlatformException falls back to a .wav (RIFF) file', () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        throw PlatformException(code: 'encode_failed', message: 'boom');
      });

      final outBase = '${tempDir.path}/NUI';
      final result = await AacMethodChannelEncoder().encodeToFile(
        samples: List<int>.filled(16000, 0),
        sampleRateHz: 16000,
        outPathWithoutExtension: outBase,
      );

      expect(result.path, '$outBase.wav');
      expect(result.format, EncodeResult.formatWav);
      final file = File('$outBase.wav');
      expect(file.existsSync(), isTrue);
      expect(String.fromCharCodes(file.readAsBytesSync().sublist(0, 4)), 'RIFF');
    });

    test('missing platform handler (MissingPluginException) falls back to WAV',
        () async {
      // Intentionally register no handler on the channel.
      final outBase = '${tempDir.path}/NUI';
      final result = await AacMethodChannelEncoder().encodeToFile(
        samples: List<int>.filled(8000, 123),
        sampleRateHz: 16000,
        outPathWithoutExtension: outBase,
      );

      expect(result.path, '$outBase.wav');
      expect(result.format, EncodeResult.formatWav);
      final file = File('$outBase.wav');
      expect(file.existsSync(), isTrue);
      expect(String.fromCharCodes(file.readAsBytesSync().sublist(0, 4)), 'RIFF');
    });

    test('WAV fallback header claims mono, 16-bit, and the requested rate',
        () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        throw PlatformException(code: 'encode_failed');
      });

      final outBase = '${tempDir.path}/NUI';
      const sampleRateHz = 22050;
      await AacMethodChannelEncoder().encodeToFile(
        samples: List<int>.filled(100, 7),
        sampleRateHz: sampleRateHz,
        outPathWithoutExtension: outBase,
      );

      final view = ByteData.sublistView(File('$outBase.wav').readAsBytesSync());
      expect(view.getUint16(22, Endian.little), 1, reason: 'mono');
      expect(view.getUint32(24, Endian.little), sampleRateHz,
          reason: 'sample rate');
      expect(view.getUint16(34, Endian.little), 16, reason: 'bits per sample');
    });
  });
}
