/// One SNR-series entry produced by a single pipeline cycle: the wall-clock
/// instant it was computed at, and that cycle's 8-band deficit SNR values
/// (dB) — `SnippetAnalysis.freqSummaryDb`.
class SnrEntry {
  final DateTime ts;
  final List<double> snrDb;

  const SnrEntry(this.ts, this.snrDb);
}

/// Bounded in-RAM log of per-pipeline-cycle SNR-band series.
///
/// Mirrors `TranscriptLog` exactly, just carrying SNR bands instead of
/// transcript text — the engine keeps one of each, sized to the
/// same retention window, so an NUI bundle's `snapshot.json` series
/// and `transcript.txt` cover the identical span.
///
/// RAM-only by design:
/// there is no file-backed store anywhere in this class and there must
/// never be one. The NUI bundle writer (`NuiWriter`)
/// reads
/// the entries covering a trigger's span at capture time and writes them
/// into `snapshot.json`'s SNR series. Do not add a persist/flush method
/// here.
class SnrLog {
  /// How long an entry is kept, relative to the most recently added
  /// timestamp — mirrors the rolling buffer's window (the engine passes
  /// the same value both `TranscriptLog` and this are sized from, task
  /// 4.3).
  final Duration maxRetention;

  final List<SnrEntry> _entries = [];

  SnrLog({required this.maxRetention});

  /// Appends `(ts, snrDb)` and trims every entry older than [maxRetention]
  /// relative to [ts]. Callers are expected to add in chronological order
  /// (each pipeline cycle as it completes), same convention as
  /// `TranscriptLog.add`/`RingBuffer.push`.
  void add(DateTime ts, List<double> snrDb) {
    _entries.add(SnrEntry(ts, List.unmodifiable(snrDb)));
    final cutoff = ts.subtract(maxRetention);
    _entries.removeWhere((e) => e.ts.isBefore(cutoff));
  }

  /// Entries with `start <= ts <= end` (both bounds inclusive), in
  /// chronological order.
  List<SnrEntry> entriesWithin(DateTime start, DateTime end) => _entries
      .where((e) => !e.ts.isBefore(start) && !e.ts.isAfter(end))
      .toList(growable: false);
}
