import '../features/analysis/band_snr.dart';
import '../features/analysis/noise_level.dart';
import '../features/learning/difficulty_model.dart';
import '../features/storage/analysis_store.dart';

/// Aggregated view over the persisted analysis events, grouped by noise level.
/// Pure data, computed
/// in memory on open.
class AnalysisSummary {
  final int eventCount;
  final Map<NoiseLevel, int> countPerLevel;
  final Map<NoiseLevel, double> propensityPerLevel;
  final List<double> avgFreqSummaryDb;

  const AnalysisSummary({
    required this.eventCount,
    required this.countPerLevel,
    required this.propensityPerLevel,
    required this.avgFreqSummaryDb,
  });

  static AnalysisSummary fromEvents(
      List<AnalysisEvent> events, DifficultyModel model) {
    final counts = <NoiseLevel, int>{};
    final propSums = <NoiseLevel, double>{};
    final freqSums = List<double>.filled(8, 0);
    for (final e in events) {
      final level = e.noiseLevel;
      counts[level] = (counts[level] ?? 0) + 1;
      propSums[level] = (propSums[level] ?? 0) +
          model.predict(difficultyFeatures(level, e.freqSummaryDb));
      for (var b = 0; b < 8; b++) {
        freqSums[b] += e.freqSummaryDb[b];
      }
    }
    return AnalysisSummary(
      eventCount: events.length,
      countPerLevel: counts,
      propensityPerLevel: {
        for (final l in counts.keys) l: propSums[l]! / counts[l]!,
      },
      avgFreqSummaryDb: events.isEmpty
          ? List.filled(8, 0)
          : [for (final s in freqSums) s / events.length],
    );
  }
}

/// One recommendation line for the card.
class Recommendation {
  final String title;
  final String body;
  const Recommendation(this.title, this.body);
}

const _hardTier = 0.6;
const _mixedTier = 0.35;
const _audiologistBandGapDb = 10.0;

/// Deterministic rule table, one entry per noise level.
/// All wording is centralised here.
List<Recommendation> recommendationsFor(AnalysisSummary s) {
  final out = <Recommendation>[];
  const levelTexts = {
    NoiseLevel.loud: (
      'loud surroundings',
      'In loud surroundings, move to a quieter spot away from speakers and '
          'machines, face the person you talk to, and use your hearing '
          'aid\'s noise program if available.'
    ),
    NoiseLevel.moderate: (
      'moderate noise',
      'With moderate background noise, reduce the distance to the speaker '
          'and ask for one speaker at a time.'
    ),
    NoiseLevel.quiet: (
      'quiet surroundings',
      'Trouble in quiet surroundings points to the hearing itself rather '
          'than the noise: bring it to your next fitting appointment.'
    ),
  };
  for (final entry in levelTexts.entries) {
    final p = s.propensityPerLevel[entry.key];
    if (p == null) continue;
    final name = entry.value.$1;
    if (p >= _hardTier) {
      out.add(Recommendation('Difficult: $name', entry.value.$2));
    } else if (p >= _mixedTier) {
      out.add(Recommendation(
          'Mixed: $name', 'Occasionally difficult. ${entry.value.$2}'));
    }
  }

  // Audiologist note: bands markedly below the profile median.
  if (s.eventCount > 0) {
    final sorted = List<double>.from(s.avgFreqSummaryDb)..sort();
    final median = sorted[4];
    for (var b = 0; b < 8; b++) {
      if (median - s.avgFreqSummaryDb[b] >= _audiologistBandGapDb) {
        final lo = deficitBandEdgesHz[b].round();
        final hi = deficitBandEdgesHz[b + 1].round();
        out.add(Recommendation(
          'Note for your audiologist',
          'Noticeably low signal-to-noise profile in the $lo–$hi Hz band. '
              'Bring this to your next fitting appointment (the EQ curve '
              'below is guidance, not a prescription).',
        ));
        break;
      }
    }
  }

  if (out.isEmpty) {
    out.add(const Recommendation(
      'All clear',
      'No notably difficult situations detected yet. The app keeps '
          'learning with every analyzed conversation.',
    ));
  }
  return out;
}
