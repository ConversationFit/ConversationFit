import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';

import '../stt/wav_writer.dart';

/// Result of a snippet encode: the file actually written and the audio
/// format label recorded for it.
///
/// [format] lands **verbatim** in the NUI bundle's `snapshot.json`
/// `audioFormat` field, so the two contract values are a
/// stable wire format — do not rename them without a schema bump. [path]
/// is the `outPathWithoutExtension` the caller passed plus the extension
/// matching the format (`.m4a` for AAC, `.wav` for the PCM fallback).
class EncodeResult {
  /// AAC-LC, 64 kbps, mono, muxed into an MPEG-4 (`.m4a`) container.
  static const String formatAac = 'aac-64k-mono';

  /// Uncompressed signed 16-bit PCM in a RIFF/WAVE (`.wav`) container —
  /// the fallback when the platform AAC encoder is unavailable.
  static const String formatWav = 'pcm16-wav';

  /// Absolute path of the file that was written.
  final String path;

  /// One of [formatAac] or [formatWav]; recorded verbatim in `snapshot.json`.
  final String format;

  const EncodeResult({required this.path, required this.format});
}

/// Encodes a PCM16 mono snippet to an on-disk audio file for an NUI
/// bundle. The retrospect-window bundle writer owns
/// the caller side and consumes [EncodeResult]; this seam owns how the
/// samples become a file and which format label is reported.
abstract class SnippetEncoder {
  /// Encodes [samples] (signed 16-bit PCM, mono — the same convention as
  /// `RingBuffer`/`buildPcm16WavBytes`) at [sampleRateHz] and writes the
  /// result to [outPathWithoutExtension] plus a format-appropriate
  /// extension. Returns the written [EncodeResult.path] and its
  /// [EncodeResult.format].
  Future<EncodeResult> encodeToFile({
    required List<int> samples,
    required int sampleRateHz,
    required String outPathWithoutExtension,
  });
}

/// AAC/M4A encoder backed by a platform [MethodChannel] (Android's built-in
/// `MediaCodec` AAC-LC encoder), with an in-process WAV fallback.
///
/// The channel is asked to encode PCM16 → AAC-LC at [bitRateBps] mono into
/// an `.m4a` file. On **any** encoder unavailability — a
/// [MissingPluginException] (no platform implementation, e.g. host tests or
/// an unsupported ABI), a [PlatformException] (the platform reported
/// `encode_failed`/`bad_args`, or codec init failed), or any non-`true`
/// reply — this falls back internally: it writes `<path>.wav` via
/// [buildPcm16WavBytes] and returns [EncodeResult.formatWav]. It never
/// throws for encoder unavailability; a genuine I/O error while writing the
/// WAV fallback may propagate.
class AacMethodChannelEncoder implements SnippetEncoder {
  /// Platform channel name shared with the Android [MethodChannel] handler
  /// registered in `MainActivity.configureFlutterEngine`.
  static const String channelName =
      'org.openlabs.conversationfit/incident_audio';

  /// AAC bitrate requested from the platform encoder: 64 kbps mono.
  /// Matches the `aac-64k-mono` format label.
  static const int bitRateBps = 64000;

  final MethodChannel _channel;

  /// [channel] defaults to the real platform channel; host tests inject a
  /// fake (or register a mock handler on a same-named channel) to exercise
  /// both the success and the fallback paths.
  AacMethodChannelEncoder({MethodChannel? channel})
      : _channel = channel ?? const MethodChannel(channelName);

  @override
  Future<EncodeResult> encodeToFile({
    required List<int> samples,
    required int sampleRateHz,
    required String outPathWithoutExtension,
  }) async {
    final m4aPath = '$outPathWithoutExtension.m4a';
    try {
      final ok = await _channel.invokeMethod<bool>(
        'encodePcm16ToM4a',
        <String, Object?>{
          'pcm': _pcm16LeBytes(samples),
          'sampleRateHz': sampleRateHz,
          'bitRateBps': bitRateBps,
          'outPath': m4aPath,
        },
      );
      if (ok == true) {
        return EncodeResult(path: m4aPath, format: EncodeResult.formatAac);
      }
      // Any non-true reply is treated as a platform-side encode failure.
    } on MissingPluginException {
      // No platform implementation registered — fall through to WAV.
    } on PlatformException {
      // Platform reported an error / codec init failed — fall through to WAV.
    }
    return _writeWavFallback(
      samples: samples,
      sampleRateHz: sampleRateHz,
      outPathWithoutExtension: outPathWithoutExtension,
    );
  }

  Future<EncodeResult> _writeWavFallback({
    required List<int> samples,
    required int sampleRateHz,
    required String outPathWithoutExtension,
  }) async {
    final wavPath = '$outPathWithoutExtension.wav';
    final bytes = buildPcm16WavBytes(samples: samples, sampleRateHz: sampleRateHz);
    await File(wavPath).writeAsBytes(bytes, flush: true);
    return EncodeResult(path: wavPath, format: EncodeResult.formatWav);
  }

  /// Packs [samples] as little-endian signed 16-bit PCM bytes — the wire
  /// shape the platform handler decodes back into a `ByteArray`.
  static Uint8List _pcm16LeBytes(List<int> samples) {
    final bytes = Uint8List(samples.length * 2);
    final view = ByteData.sublistView(bytes);
    for (var i = 0; i < samples.length; i++) {
      view.setInt16(i * 2, samples[i], Endian.little);
    }
    return bytes;
  }
}
