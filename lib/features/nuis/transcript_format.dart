/// Header conventions for a bundle's `transcript.txt`, plus a
/// transcript post-processing step.
///
/// A bundle keeps a single `transcript.txt`. Its first line marks whether the
/// body is still the cheap capture-time cycle log (*provisional*) or a real
/// transcription of the bundle's own persisted audio produced on review
/// (*full*). This file owns those markers and the classifier; the writer
/// imports [provisionalTranscriptHeader] and the review service
/// builds the full header from [fullTranscriptHeaderPrefix].
library;

import '../stt/stt_engine.dart' show SttSegment;

/// First line of a `transcript.txt` that still carries the per-cycle log
/// sliced at capture time rather than a transcription of the bundle's audio.
/// Written verbatim by `NuiWriter._writeTranscript`.
const String provisionalTranscriptHeader = '# provisional: per-cycle transcript';

/// Prefix of the first line of a `transcript.txt` that HAS been transcribed
/// from the bundle's persisted audio on review. The full header reads
/// `# transcribed from audio: <variant> <UTC timestamp>`; the review service
/// owns the suffix — this file owns only the marker prefix that distinguishes
/// a full transcript from a provisional one.
const String fullTranscriptHeaderPrefix = '# transcribed from audio:';

/// Whether [content] — the raw bytes of a bundle `transcript.txt` — is still
/// provisional, i.e. NOT yet transcribed from the bundle's own audio.
///
/// True when the file is empty/blank, or when its first non-empty line does
/// not begin with [fullTranscriptHeaderPrefix]. A headerless bundle and one
/// with a `# provisional: …` header therefore read as provisional and
/// upgrades itself on first review.
bool transcriptIsProvisional(String content) {
  final trimmed = content.trimLeft();
  if (trimmed.isEmpty) return true;
  final firstLine = trimmed.split('\n').first;
  return !firstLine.startsWith(fullTranscriptHeaderPrefix);
}

/// The `<model>-<quantization>` label a full transcript's header names (the
/// first token after [fullTranscriptHeaderPrefix]), or null for a provisional,
/// headerless or unreadable [content].
String? transcriptModelOf(String content) {
  final firstLine = content.trimLeft().split('\n').first;
  if (!firstLine.startsWith(fullTranscriptHeaderPrefix)) return null;
  final rest = firstLine.substring(fullTranscriptHeaderPrefix.length).trim();
  final label = rest.split(RegExp(r'\s+')).first;
  return label.isEmpty ? null : label;
}

/// Key of the optional decode-time token at the end of a full header,
/// `decode_ms=<n>`. Headers written before it existed lack it.
const String decodeMsKey = 'decode_ms';

/// How long the run that wrote [content] took to decode, in milliseconds, or
/// null when the header carries no `decode_ms=<n>` token (old files,
/// provisional or headerless content).
int? transcriptDecodeMsOf(String content) {
  final firstLine = content.trimLeft().split('\n').first;
  if (!firstLine.startsWith(fullTranscriptHeaderPrefix)) return null;
  final match = RegExp('(?:^|\\s)$decodeMsKey=(\\d+)(?:\\s|\$)').firstMatch(firstLine);
  return match == null ? null : int.tryParse(match.group(1)!);
}

/// Whether a header [label] from [transcriptModelOf] names the Turbo model.
bool isTurboTranscriptModel(String? label) =>
    label != null && label.startsWith('large-v3-turbo');

/// Merges runs of consecutive [segments] whose text is identical after
/// normalisation (trim, lower-case, internal-whitespace collapse) into a single
/// segment spanning `[first.from, last.to]` and carrying the **first** run
/// member's (original, un-normalised) text.
///
/// This kills whisper's repetition-loop hallucination — e.g. the same phrase
/// emitted three times back-to-back — without disturbing distinct lines.
/// Non-adjacent repeats are left untouched (only *consecutive* runs collapse),
/// preserving genuine repetition separated by other speech.
List<SttSegment> collapseRepeats(List<SttSegment> segments) {
  if (segments.isEmpty) return const <SttSegment>[];

  final out = <SttSegment>[];
  var runFirst = segments.first;
  var runLast = segments.first;
  var runKey = _normalizeText(runFirst.text);

  void flush() {
    // Emit the run as one segment: first member's text, span first→last.
    out.add(SttSegment(
      from: runFirst.from,
      to: runLast.to,
      text: runFirst.text,
    ));
  }

  for (var i = 1; i < segments.length; i++) {
    final segment = segments[i];
    final key = _normalizeText(segment.text);
    if (key == runKey) {
      // Same text as the current run → extend it.
      runLast = segment;
    } else {
      flush();
      runFirst = segment;
      runLast = segment;
      runKey = key;
    }
  }
  flush();

  return out;
}

/// Normalises segment text for repeat detection: trimmed, lower-cased, with
/// every internal whitespace run collapsed to a single space.
String _normalizeText(String text) =>
    text.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');

/// The model name of a `<model>-<quantization>` header label, without the
/// quantization (`small-q5_1` becomes `small`).
String transcriptModelName(String label) {
  final m = RegExp(r'^(.*)-(?:q\d+_\d+|fp\d+|f\d+)$').firstMatch(label);
  return m == null ? label : m.group(1)!;
}

/// Decode time as seconds with one decimal, `10.7 s`.
String formatDecodeSeconds(int ms) => '${(ms / 1000).toStringAsFixed(1)} s';

/// Heading of one transcript section: [name], then the decode time in
/// parentheses when it is known, e.g. `small (37.2 s)`.
String transcriptHeading(String name, int? decodeMs) =>
    decodeMs == null ? name : '$name (${formatDecodeSeconds(decodeMs)})';

/// Heading of the live transcript: `Live transcript (base, 10.7 s)`, with
/// whichever of [model] and [sttMs] is unknown left out, and `rejected:
/// unreliable` added when the reliability gate threw the text out.
String liveTranscriptHeading(String? model, int? sttMs,
    {bool rejected = false}) {
  final parts = [
    if (model != null && model.isNotEmpty) model,
    if (sttMs != null) formatDecodeSeconds(sttMs),
    if (rejected) 'rejected: unreliable',
  ];
  return parts.isEmpty
      ? 'Live transcript'
      : 'Live transcript (${parts.join(', ')})';
}

/// Heading of the Turbo section: `Turbo, large-v3-turbo (286.5 s)`.
String turboTranscriptHeading(String? label, int? decodeMs) {
  final name = label == null ? 'Turbo' : 'Turbo, ${transcriptModelName(label)}';
  return transcriptHeading(name, decodeMs);
}
