import 'audio_buffer.dart';
import 'ring_buffer.dart';

/// Default snippet window for STT — matches the speech-to-text spec default
/// AND the on-device STT runtime's fixed 30 s processing window: shorter
/// input is zero-padded to 30 s before inference, so a sub-30 s snippet
/// costs identical inference cost while analyzing less audio.
const Duration defaultSnippetWindow = Duration(seconds: 30);

/// Builds an [AudioSnippet] from the most recent samples of [buffer]. Pure
/// RAM; never touches disk. If the buffer holds fewer samples than `length`
/// asks for, the returned snippet is shorter (whatever is available).
AudioSnippet extractSnippet(
  RingBuffer buffer, {
  Duration length = defaultSnippetWindow,
}) {
  if (length <= Duration.zero) {
    throw ArgumentError.value(length, 'length', 'must be positive');
  }
  final wanted = (length.inMilliseconds * buffer.sampleRateHz) ~/ 1000;
  final all = buffer.snapshot();
  final samples =
      all.length <= wanted ? all : all.sublist(all.length - wanted);
  return AudioSnippet(
    samples: samples,
    sampleRateHz: buffer.sampleRateHz,
    capturedAt: DateTime.now(),
  );
}
