/// A bounded snippet of PCM audio samples.
class AudioSnippet {
  final List<int> samples;
  final int sampleRateHz;
  final DateTime capturedAt;

  const AudioSnippet({
    required this.samples,
    required this.sampleRateHz,
    required this.capturedAt,
  });

  Duration get duration =>
      Duration(milliseconds: (samples.length * 1000) ~/ sampleRateHz);
}

/// Contract for the rolling RAM audio buffer. Production implementation (§3)
/// wires the platform microphone via the `record` package.
abstract class AudioBuffer {
  /// The newest [length] of buffered audio, or the implementation's
  /// configured snippet window when [length] is omitted.
  ///
  /// The no-argument call keeps exactly its original meaning, so every caller
  /// written before [length] existed is unaffected. An implementation SHALL
  /// clamp [length] to what it actually holds: asking for more audio than the
  /// buffer retains returns what there is, shorter, rather than failing. The
  /// engine asks for the stretch since its previous judged window and lets
  /// the buffer decide how much of it survives.
  Future<AudioSnippet> latestSnippet({Duration? length});
}
