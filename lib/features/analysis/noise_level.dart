/// Coarse noise level of a cycle, derived from its stored `rms_dbfs` at
/// display time so the bands can move without touching stored data. The
/// one acoustic grouping the app has.
enum NoiseLevel { quiet, moderate, loud }

/// Below this a window reads as quiet. Nominal phone-mic level, not a
/// calibrated sound pressure.
const double quietBelowDbfs = -45;

/// At or above this a window reads as loud. Nominal phone-mic level, not a
/// calibrated sound pressure.
const double loudFromDbfs = -30;

/// The level for [rmsDbfs], or null when no level was stored.
NoiseLevel? noiseLevelOf(double? rmsDbfs) {
  if (rmsDbfs == null) return null;
  if (rmsDbfs < quietBelowDbfs) return NoiseLevel.quiet;
  if (rmsDbfs >= loudFromDbfs) return NoiseLevel.loud;
  return NoiseLevel.moderate;
}

/// The level as every surface shows it: its name, or "not measured".
String noiseLevelText(double? rmsDbfs) =>
    noiseLevelOf(rmsDbfs)?.name ?? 'not measured';

/// The `rms_dbfs` stored in a snapshot.json (NUI bundle or recorded cycle),
/// or null when absent or not a finite number. Other snapshot keys are
/// ignored.
double? snapshotRmsDbfs(Map<String, Object?> snapshot) {
  final rms = snapshot['rms_dbfs'];
  return rms is num && rms.isFinite ? rms.toDouble() : null;
}
