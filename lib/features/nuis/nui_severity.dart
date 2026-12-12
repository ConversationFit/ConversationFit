import '../analysis/noise_level.dart';

/// Coarse severity of one NUI. Persisted by
/// [NuiSeverity.name] as `snapshot.json`'s `severity`.
enum NuiSeverity { low, medium, high }

/// The severity for [cueHits] distinct cue-bearing clauses in the judged
/// window: 0 or 1 low, 2 medium, 3 or more high; a loud
/// [rmsDbfs] raises it one step, capped at high.
NuiSeverity nuiSeverityOf(int cueHits, double? rmsDbfs) {
  final base = cueHits >= 3
      ? 2
      : cueHits == 2
          ? 1
          : 0;
  final loud = noiseLevelOf(rmsDbfs) == NoiseLevel.loud;
  final step = loud && base < 2 ? base + 1 : base;
  return NuiSeverity.values[step];
}

/// The severity stored in [snapshot], or null when the key is missing or
/// holds anything but a known value (older bundles lack it).
NuiSeverity? snapshotSeverity(Map<String, Object?> snapshot) {
  final raw = snapshot['severity'];
  for (final severity in NuiSeverity.values) {
    if (severity.name == raw) return severity;
  }
  return null;
}
