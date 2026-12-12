import '../audio_capture/audio_buffer.dart';

class SttResult {
  final String transcript;
  final int latencyMs;

  const SttResult({required this.transcript, required this.latencyMs});
}

/// One audio-relative transcription segment: [from]/[to] are
/// offsets measured from the *start of the transcribed audio*, independent
/// of wall clock, and [text] is the recognized fragment. Produced by the
/// segment-timestamped file path ([WhisperSttEngine.transcribeWavFile]) and
/// consumed by the review-time transcription service, whose output aligns
/// with the NUI player's position. Ordering by [from] is
/// preserved from the underlying whisper response; this type adds no sort.
class SttSegment {
  final Duration from;
  final Duration to;
  final String text;

  const SttSegment({required this.from, required this.to, required this.text});
}

/// On-device speech-to-text contract. Production (§4) loads a Whisper-class
/// model picked by spike `s2_stt_quantization`.
abstract class SttEngine {
  Future<SttResult> transcribe(AudioSnippet snippet);
}
