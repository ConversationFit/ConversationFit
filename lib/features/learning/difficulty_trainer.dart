import 'dart:math' as math;

import '../storage/analysis_store.dart';
import 'difficulty_model.dart';
import 'model_store.dart';
import 'synthetic_priors.dart';

/// The fine-tune entrypoint the [DetectionEngine] stop-hook and the Learning
/// card's "Train now" both call. A function-typed seam so tests
/// can observe or throw; [DifficultyTrainer.train] is the production
/// implementation. Mirrors [DifficultyTrainer.train]'s required parameters —
/// its optional `clock` is defaulted by the callee.
typedef DifficultyTrainerHook = Future<TrainOutcome?> Function({
  required AnalysisStore store,
  required DifficultyModel model,
  required DifficultyModelStore modelStore,
});

/// Result of a fine-tune run. A `null` return — not this type —
/// signals a no-op that writes no checkpoint: either the store holds zero
/// events, or the event set is unchanged since the last fine-tune (nothing
/// new to learn — see [DifficultyTrainer.train]'s no-new-data guard).
class TrainOutcome {
  /// The statistics this run persisted to the checkpoint.
  final TrainingStats stats;
  const TrainOutcome(this.stats);
}

/// Fine-tunes the difficulty model from the real labelled events in the
/// [AnalysisStore].
///
/// One recipe, two callers ([DetectionEngine.stop] at capture teardown and
/// the Learning card): adaptation without forgetting — the full event set
/// mapped through the same [difficultyFeatures] path as inference, user
/// labels oversampled over the detector's weak ones, a deterministic
/// synthetic-prior replay batch mixed in as the regularizer against
/// catastrophic forgetting, a low learning rate and few epochs (fine-tuning,
/// not re-initialization). Every run that has something new to learn retrains
/// over the full event set — no incremental bookkeeping to corrupt.
///
/// Because a run continues SGD from the model's already-adapted weights,
/// re-running over an
/// *unchanged* event set would compound epochs from a moving start point and
/// overfit the same tiny batch while the reported loss kept falling on zero
/// new information. So a run is a no-op unless the event set changed since the
/// last fine-tune, matched by a persisted [TrainingStats.datasetFingerprint] —
/// which also makes the checkpoint reproducible across the model's lifetime
/// (repeated "Train now" presses or capture start/stop toggles converge to one
/// fine-tune per data change, not one per press).
class DifficultyTrainer {
  DifficultyTrainer._();

  /// Fixed seed for the synthetic-prior replay batch: the
  /// forgetting regularizer must be reproducible run to run.
  static const int replaySeed = 20260722;

  /// Fixed seed for the combined-dataset shuffle: deterministic
  /// ordering ⇒ reproducible tests and reproducible on-device runs.
  static const int shuffleSeed = 424242;

  /// User-source events count this many times against a detector event's one
  /// User labels are ground truth, detector labels are weak.
  static const int userOversample = 3;

  /// Fine-tune schedule, deliberately gentler than bootstrap's
  /// 30 × 0.05 — this adapts the bootstrapped weights, it doesn't retrain
  /// from scratch.
  static const int epochs = 5;
  static const double learningRate = 0.01;

  /// Cap on the synthetic replay batch: `min(realSamples, 500)`.
  static const int maxReplaySamples = 500;

  /// Fine-tunes [model] from [store]'s events and persists it via
  /// [modelStore]. Returns the run's [TrainOutcome], or null for a no-op that
  /// writes nothing: the store holds zero events, or the event set is
  /// unchanged since the last fine-tune (nothing new to learn — the no-new-data
  /// guard below). [clock] stamps the last-trained time — injected so tests can
  /// pin it; defaults to the wall clock.
  static Future<TrainOutcome?> train({
    required AnalysisStore store,
    required DifficultyModel model,
    required DifficultyModelStore modelStore,
    DateTime Function()? clock,
  }) async {
    final now = clock ?? DateTime.now;
    final events = trainableEvents(await store.events());
    if (events.isEmpty) return null;

    // No-new-data guard (class doc): a run continues SGD from the current
    // (already-adapted) weights, so re-running over an unchanged event set
    // compounds epochs and overfits with zero new information while the
    // reported loss keeps falling. Skip — writing nothing — when the event set
    // matches the one the last fine-tune trained over. A collision or a
    // recomputed-mismatch only costs a skipped or redundant run, never a
    // corrupt model, because there is no incremental bookkeeping to corrupt.
    final fingerprint = datasetFingerprint(events);
    if (fingerprint == model.stats.datasetFingerprint) return null;

    // Loss before/after is measured over the REAL events once each — the
    // number the operator sees describes their data, not the oversampling
    // or the replay mix.
    final realOnce = [
      for (final e in events)
        (difficultyFeatures(e.noiseLevel, e.freqSummaryDb), e.difficulty),
    ];
    final userLabelled =
        events.where((e) => e.source == EventSource.user).length;

    final lossBefore = _meanBce(model, realOnce);

    final batch = assembleBatch(events);
    for (var e = 0; e < epochs; e++) {
      model.trainEpoch(batch, learningRate: learningRate);
    }

    final lossAfter = _meanBce(model, realOnce);

    model.stats = TrainingStats(
      trainRuns: model.stats.trainRuns + 1,
      lastTrainedAtMillis: now().millisecondsSinceEpoch,
      trainedOnEvents: events.length,
      userLabelledEvents: userLabelled,
      lossBefore: lossBefore,
      lossAfter: lossAfter,
      datasetFingerprint: fingerprint,
    );
    await modelStore.save(model);
    return TrainOutcome(model.stats);
  }

  /// The subset of [events] a fine-tune may learn from: everything except the cycles the
  /// reliability gate stopped.
  ///
  /// A reliability-gated window DID carry speech and could not be judged, so
  /// its `difficulty=false` is the absence of a verdict, not a negative label.
  /// Training on it teaches the model that an unjudged acoustic context is
  /// trouble-free, on a window where nobody knows.
  ///
  /// A speech-gated event stays IN, deliberately: it held under the minimum
  /// detected speech, so it is a genuine acoustic true negative, and the
  /// comprehension-detection spec requires it: "Gated cycles still record
  /// their acoustic metadata (RMS level, SNR summary) so the history
  /// and the personalised model see quiet windows as true negatives." The two
  /// gates are not interchangeable here; do not fold them together.
  ///
  /// Applied where [train] reads the store, so it also scopes the reported
  /// loss, the trained-on count and the dataset fingerprint. Rows without a
  /// gate reason are trainable, so older checkpoints keep their fingerprint
  /// and do not retrain.
  static List<AnalysisEvent> trainableEvents(List<AnalysisEvent> events) => [
        for (final e in events)
          if (e.gateReason != GateReason.transcriptUnreliable) e,
      ];

  /// Order-sensitive fingerprint of the training-relevant fields of [events]
  /// (row identity, difficulty label, noise level, writer source, and the
  /// quantised freq-summary) — the inputs that actually change what a fine-tune
  /// learns. Adds, deletes, and relabels all move it; a re-read of the same
  /// rows leaves it fixed, which is what lets [train] recognise "no new data".
  /// Built from value types only, so it is deterministic within and across
  /// process runs (unlike identity hashing).
  /// Order-sensitive fingerprint over each event's training-relevant
  /// fields. FNV-1a over a canonical field string — NOT `Object.hashAll`,
  /// whose values Dart does not guarantee stable across program runs: this
  /// fingerprint is PERSISTED in the checkpoint and compared after app
  /// restarts, so a run-seeded hash would silently downgrade the
  /// no-new-data guard to "one redundant fine-tune per launch". Masked to
  /// 63 bits so the persisted JSON value stays a positive fixnum.
  static int datasetFingerprint(List<AnalysisEvent> events) {
    const fnvPrime = 0x100000001b3;
    var h = 0xcbf29ce484222325;
    void mix(String s) {
      for (final c in s.codeUnits) {
        h = ((h ^ c) * fnvPrime) & 0x7fffffffffffffff;
      }
      h = ((h ^ 0x1f) * fnvPrime) & 0x7fffffffffffffff; // field separator
    }

    mix('${events.length}');
    for (final e in events) {
      mix('${e.id}|${e.difficulty}|${e.noiseLevel.index}|${e.source.index}|'
          '${e.freqSummaryDb.join(',')}');
    }
    return h;
  }

  /// Assembles the exact (deterministic) sample batch a fine-tune trains
  /// over: every event mapped through [difficultyFeatures] with
  /// user-source events repeated [userOversample]×, plus a fixed-seed
  /// synthetic-prior replay batch of `min(realSamples, 500)`, then a
  /// fixed-seed shuffle of the combined set. Split out as the single source
  /// of truth for what the trainer feeds the model — and so the privacy
  /// suite can audit that a fine-tune batch carries only derived
  /// features (bounded 11-vectors), never PCM or transcript text.
  static List<(List<double>, bool)> assembleBatch(List<AnalysisEvent> events) {
    final real = <(List<double>, bool)>[];
    for (final e in events) {
      final sample =
          (difficultyFeatures(e.noiseLevel, e.freqSummaryDb), e.difficulty);
      final repeats = e.source == EventSource.user ? userOversample : 1;
      for (var i = 0; i < repeats; i++) {
        real.add(sample);
      }
    }
    final replay = SyntheticPriors(replaySeed)
        .batch(math.min(real.length, maxReplaySamples));
    final combined = [...real, ...replay];
    combined.shuffle(math.Random(shuffleSeed));
    return combined;
  }

  /// Mean binary cross-entropy of [model] over [samples] without mutating
  /// the weights — the pure counterpart of [DifficultyModel.trainEpoch]'s
  /// in-loop loss, using the identical clamping so before/after are
  /// comparable.
  static double _meanBce(
    DifficultyModel model,
    List<(List<double>, bool)> samples,
  ) {
    if (samples.isEmpty) return 0.0;
    var lossSum = 0.0;
    for (final (x, label) in samples) {
      final y = label ? 1.0 : 0.0;
      final p = model.predict(x);
      lossSum -= y * math.log(p.clamp(1e-12, 1.0)) +
          (1 - y) * math.log((1 - p).clamp(1e-12, 1.0));
    }
    return lossSum / samples.length;
  }
}
