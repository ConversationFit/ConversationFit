import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';

import 'package:conversationfit/features/nuis/snippet_encoder.dart';

/// On-device/emulator exercise of the NUI-audio encoder seam: drive the REAL
/// platform channel with synthesized PCM and assert the [EncodeResult] contract
/// holds whichever path the platform takes.
///
/// NOT run in CI: it needs an Android emulator/device, and
/// `flutter test integration_test` overwrites app-debug.apk and uninstalls
/// the app. Run it only on a dedicated test device. The AAC-success
/// assertion needs arm64 hardware; the
/// x86_64 emulator may legitimately take the WAV fallback, so the real-channel
/// case accepts either contract value and logs which one it took.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('real channel encodes ~1s PCM to a contract audio file',
      (tester) async {
    final dir = await getApplicationSupportDirectory();
    final outBase = '${dir.path}/NUI_encoder_probe';
    for (final ext in const ['.m4a', '.wav']) {
      final f = File('$outBase$ext');
      if (f.existsSync()) f.deleteSync();
    }

    const sampleRateHz = 16000;
    final samples = _sinePcm(sampleRateHz: sampleRateHz, seconds: 1.0);

    final result = await AacMethodChannelEncoder().encodeToFile(
      samples: samples,
      sampleRateHz: sampleRateHz,
      outPathWithoutExtension: outBase,
    );

    // Device->host transport: log which path the platform took.
    // ignore: avoid_print
    print('ENCODER|path=${result.path}|format=${result.format}');

    expect(result.format,
        anyOf(EncodeResult.formatAac, EncodeResult.formatWav));
    final produced = File(result.path);
    expect(produced.existsSync(), isTrue);
    expect(produced.lengthSync(), greaterThan(0));
    // The extension always matches the reported format.
    final expectedExt =
        result.format == EncodeResult.formatAac ? '.m4a' : '.wav';
    expect(result.path.endsWith(expectedExt), isTrue);
  });

  testWidgets('an always-failing channel forces the WAV fallback',
      (tester) async {
    final dir = await getApplicationSupportDirectory();
    final outBase = '${dir.path}/NUI_encoder_forced_fallback';
    final wav = File('$outBase.wav');
    if (wav.existsSync()) wav.deleteSync();

    final encoder =
        AacMethodChannelEncoder(channel: const _AlwaysFailingChannel());
    final result = await encoder.encodeToFile(
      samples: _sinePcm(sampleRateHz: 16000, seconds: 0.5),
      sampleRateHz: 16000,
      outPathWithoutExtension: outBase,
    );

    expect(result.format, EncodeResult.formatWav);
    expect(result.path, '$outBase.wav');
    expect(wav.existsSync(), isTrue);
    expect(String.fromCharCodes(wav.readAsBytesSync().sublist(0, 4)), 'RIFF');
  });
}

/// A 440 Hz sine as signed 16-bit PCM samples (mono).
List<int> _sinePcm({
  required int sampleRateHz,
  required double seconds,
  double freqHz = 440,
}) {
  final n = (sampleRateHz * seconds).round();
  return List<int>.generate(
    n,
    (i) => (math.sin(2 * math.pi * freqHz * i / sampleRateHz) * 12000).round(),
  );
}

/// A [MethodChannel] whose every invocation fails, used to force the encoder
/// down its WAV fallback branch without touching the platform.
class _AlwaysFailingChannel extends MethodChannel {
  const _AlwaysFailingChannel()
      : super(AacMethodChannelEncoder.channelName);

  @override
  Future<T?> invokeMethod<T>(String method, [dynamic arguments]) async {
    throw PlatformException(code: 'encode_failed', message: 'forced fallback');
  }
}
