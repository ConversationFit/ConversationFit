import 'dart:io';

import 'package:flutter/foundation.dart';

import 'difficulty_model.dart';
import 'synthetic_priors.dart';

/// Persistence + bootstrap lifecycle for the difficulty model. The
/// checkpoint lives at an app-private path injected by the caller (the
/// production wiring passes the app documents directory).
class DifficultyModelStore {
  final String checkpointPath;
  const DifficultyModelStore(this.checkpointPath);

  static const bootstrapEpochs = 30;
  static const bootstrapSamples = 2000;
  static const bootstrapSeed = 7;

  /// Monotonic suffix for [save]'s staging file so two overlapping saves —
  /// the capture-stop fine-tune hook and the Learning card's "Train now" can
  /// both reach a save on the same store — never write the same temp path.
  /// Single-isolate increments, so plain field access is race-free.
  static int _saveSeq = 0;

  /// Loads the persisted model, or bootstrap-trains one on synthetic
  /// priors and persists it (first run). Returns the model plus the
  /// per-epoch training losses when training happened.
  ///
  /// A checkpoint whose version is recognised-but-unmigratable still fails
  /// loud rather than silently discarding a newer/unknown checkpoint. A
  /// *corrupt* checkpoint (invalid JSON or missing weights: a pre-atomic-write
  /// partial file, disk corruption, or tampering) or one of another input
  /// width is recovered from rather than
  /// propagated: it would otherwise throw out of
  /// `AnalysisService.production()` and brick every analysis surface with no
  /// way back. Recovery re-bootstraps a fresh model, which the atomic [save]
  /// below then republishes over the bad file.
  Future<(DifficultyModel, List<double>?)> loadOrBootstrap() async {
    final file = File(checkpointPath);
    if (file.existsSync()) {
      try {
        return (
          DifficultyModel.fromCheckpointJson(file.readAsStringSync()),
          null,
        );
      } on StateError {
        rethrow;
      } catch (e) {
        debugPrint('DifficultyModelStore: unusable checkpoint at '
            '$checkpointPath ($e), re-bootstrapping');
      }
    }
    final model = DifficultyModel.seeded(bootstrapSeed);
    final data = SyntheticPriors(bootstrapSeed).batch(bootstrapSamples);
    final losses = <double>[];
    for (var e = 0; e < bootstrapEpochs; e++) {
      losses.add(model.trainEpoch(data));
    }
    await save(model);
    return (model, losses);
  }

  /// Deletes the checkpoint, with the weights fine-tuned on the user's
  /// events and their statistics, bootstraps a fresh model and copies it
  /// into [live] when deleting all data.
  Future<void> reset(DifficultyModel live) async {
    final file = File(checkpointPath);
    if (await file.exists()) await file.delete();
    final (fresh, _) = await loadOrBootstrap();
    live.copyFrom(fresh);
  }

  /// Persists [model]'s checkpoint atomically: write a per-save staging file
  /// with `flush: true`, then rename it onto [checkpointPath]. Same
  /// convention as `settings_service._write` / `NuiWriter` — the
  /// checkpoint is never observed half-written, so an interrupted save (the
  /// hook runs at foreground-service teardown, when Android is most likely to
  /// reclaim the process) can never leave a partial file. The unique staging
  /// name also makes two *concurrent* saves safe: neither can truncate the
  /// other's bytes mid-write, and the atomic rename publishes one complete
  /// file (last writer wins) instead of an interleaved, unparseable one.
  Future<void> save(DifficultyModel model) async {
    final file = File(checkpointPath);
    file.parent.createSync(recursive: true);
    final tmp = File('${file.path}.${_saveSeq++}.tmp');
    try {
      await tmp.writeAsString(model.toCheckpointJson(), flush: true);
      await tmp.rename(file.path);
    } catch (_) {
      // Never leave a staging file behind on a failed write/rename; surface
      // the original error unchanged.
      if (tmp.existsSync()) {
        try {
          tmp.deleteSync();
        } catch (_) {}
      }
      rethrow;
    }
  }
}
