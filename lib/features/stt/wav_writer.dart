import 'dart:typed_data';

/// Builds a minimal RIFF/WAVE container around raw signed 16-bit PCM
/// samples in `sampleRateHz` mono. Header layout is the canonical 44-byte
/// PCM-WAV; no extra chunks. The result is suitable for the `whisper_ggml`
/// file handoff and for unit fixtures.
Uint8List buildPcm16WavBytes({
  required List<int> samples,
  int sampleRateHz = 16000,
  int channels = 1,
}) {
  if (channels != 1) {
    throw ArgumentError.value(channels, 'channels', 'only mono is supported');
  }
  const int bitsPerSample = 16;
  final int bytesPerSample = bitsPerSample ~/ 8;
  final int dataSize = samples.length * bytesPerSample;
  final int riffSize = 36 + dataSize;
  final int byteRate = sampleRateHz * channels * bytesPerSample;
  final int blockAlign = channels * bytesPerSample;

  final out = BytesBuilder(copy: false);
  void writeAscii(String s) => out.add(s.codeUnits);
  void writeU32LE(int v) {
    final b = ByteData(4)..setUint32(0, v, Endian.little);
    out.add(b.buffer.asUint8List());
  }

  void writeU16LE(int v) {
    final b = ByteData(2)..setUint16(0, v, Endian.little);
    out.add(b.buffer.asUint8List());
  }

  // RIFF chunk
  writeAscii('RIFF');
  writeU32LE(riffSize);
  writeAscii('WAVE');
  // fmt subchunk
  writeAscii('fmt ');
  writeU32LE(16); // PCM fmt chunk size
  writeU16LE(1); // PCM format code
  writeU16LE(channels);
  writeU32LE(sampleRateHz);
  writeU32LE(byteRate);
  writeU16LE(blockAlign);
  writeU16LE(bitsPerSample);
  // data subchunk
  writeAscii('data');
  writeU32LE(dataSize);

  // Sample payload
  final payload = ByteData(dataSize);
  for (var i = 0; i < samples.length; i++) {
    payload.setInt16(i * bytesPerSample, samples[i], Endian.little);
  }
  out.add(payload.buffer.asUint8List());

  return out.toBytes();
}
