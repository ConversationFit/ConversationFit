/// One transcript line produced by a single pipeline cycle: the audio window
/// it covers ([start], [end]) and the recognized text.
///
/// The window is the STT snippet's own audio span, captured when the engine
/// reads `latestSnippet()`: [end] is the snippet's `capturedAt`
/// (the extraction instant, i.e. the audio window END) and
/// `start = end − snippetDuration`. It is deliberately NOT the post-STT
/// recognition instant. Recognition can finish after the audio it describes,
/// so a late timestamp can exclude a line whose audio overlaps a bundle.
/// Slicing (see [TranscriptLog.linesWithin] and
/// `NuiWriter._writeTranscript`) is therefore overlap-based on this
/// window, not point-membership of a single timestamp.
class TranscriptLine {
  /// Start of the audio window this line transcribes (`end − snippetDuration`).
  final DateTime start;

  /// End of the audio window — the snippet's `capturedAt` extraction instant.
  final DateTime end;

  final String text;

  const TranscriptLine(this.start, this.end, this.text);
}

/// Bounded in-RAM log of per-pipeline-cycle transcript lines.
///
/// RAM-only by design:
/// there is no file-backed store anywhere in this class and there must
/// never be one. The engine appends one line per pipeline cycle. The NUI
/// bundle writer (`NuiWriter`) reads the lines whose audio window overlaps a
/// trigger's covered span at capture time and writes them
/// into `transcript.txt` inside the bundle. Do not add a persist/flush
/// method here.
class TranscriptLog {
  /// How long a line is kept, relative to the most recently added window
  /// end — mirrors the rolling buffer's window (the engine passes the same
  /// value both are sized from).
  final Duration maxRetention;

  final List<TranscriptLine> _lines = [];

  TranscriptLog({required this.maxRetention});

  /// Appends the audio window `[start, end]` with [text] and trims every line
  /// whose window `end` is older than [maxRetention] relative to this line's
  /// [end]. Callers are expected to add in chronological order of [end] (each
  /// pipeline cycle as it completes), same convention as `RingBuffer.push`.
  void add(DateTime start, DateTime end, String text) {
    _lines.add(TranscriptLine(start, end, text));
    final cutoff = end.subtract(maxRetention);
    _lines.removeWhere((l) => l.end.isBefore(cutoff));
  }

  /// Lines whose audio window overlaps `[start, end]` — inclusive at both
  /// edges (`line.end >= start && line.start <= end`), in insertion (i.e.
  /// chronological) order. A line whose audio only partially covers the span
  /// is included; this is the overlap semantics that fixes the
  /// device coverage regression.
  List<TranscriptLine> linesWithin(DateTime start, DateTime end) => _lines
      .where((l) => !l.end.isBefore(start) && !l.start.isAfter(end))
      .toList(growable: false);
}
