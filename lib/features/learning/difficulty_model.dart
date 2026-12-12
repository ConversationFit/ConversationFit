import 'dart:convert';
import 'dart:math' as math;

import '../analysis/noise_level.dart';

/// Feature vector for the personalised difficulty model: one-hot noise level
/// (3) ++ 8-band `freq_summary`
/// normalised from the estimator's working range (≈0–60 dB) into [0, 1].
List<double> difficultyFeatures(
    NoiseLevel level, List<double> freqSummaryDb) {
  if (freqSummaryDb.length != 8) {
    throw ArgumentError('freq_summary must have 8 bands');
  }
  return [
    for (final l in NoiseLevel.values) l == level ? 1.0 : 0.0,
    for (final v in freqSummaryDb)
      v.isFinite ? (v.clamp(0.0, 60.0)) / 60.0 : 0.0,
  ];
}

const int difficultyFeatureCount = 11;
const int _hiddenUnits = 16;

/// Checkpoint schema version for the persisted weights JSON. v2 adds the
/// `stats` block; v1 (weights
/// only) still loads — as bootstrap-only, never fine-tuned.
const int difficultyModelVersion = 2;

/// Fine-tune statistics persisted alongside the weights: the
/// closed learning loop's audit trail. All fields describe the MOST RECENT
/// fine-tune except [trainRuns], which is cumulative. Defaults describe a
/// checkpoint that has only ever been bootstrap-trained — never fine-tuned
/// from real events (also the v1 → v2 migration reading).
class TrainingStats {
  /// Cumulative number of fine-tune runs this checkpoint has undergone.
  final int trainRuns;

  /// Wall-clock instant of the most recent fine-tune, or null if never.
  final int? lastTrainedAtMillis;

  /// Distinct real events the most recent fine-tune trained over.
  final int trainedOnEvents;

  /// How many of [trainedOnEvents] carried a user-sourced label.
  final int userLabelledEvents;

  /// Mean BCE over the real events before/after the most recent fine-tune
  /// (null until the first run) — the numbers the operator sees describe
  /// their own data, not the synthetic replay mix.
  final double? lossBefore;
  final double? lossAfter;

  /// Fingerprint of the event set the most recent fine-tune trained over
  /// (null until the first run). Lets the trainer skip a re-run over an
  /// unchanged event set — repeated fine-tunes from the already-adapted
  /// weights would otherwise compound SGD and overfit with zero new
  /// information (see [DifficultyTrainer.train]'s no-new-data guard). A
  /// full-set summary recomputed each run, not incremental per-event
  /// bookkeeping that could drift out of sync.
  final int? datasetFingerprint;

  const TrainingStats({
    this.trainRuns = 0,
    this.lastTrainedAtMillis,
    this.trainedOnEvents = 0,
    this.userLabelledEvents = 0,
    this.lossBefore,
    this.lossAfter,
    this.datasetFingerprint,
  });

  /// The never-fine-tuned reading: a fresh/bootstrap-only or v1 checkpoint.
  static const TrainingStats untrained = TrainingStats();

  /// Whether this checkpoint has ever been fine-tuned from real events.
  bool get hasTrained => trainRuns > 0;

  Map<String, Object?> toJson() => {
        'trainRuns': trainRuns,
        'lastTrainedAtMillis': lastTrainedAtMillis,
        'trainedOnEvents': trainedOnEvents,
        'userLabelledEvents': userLabelledEvents,
        'lossBefore': lossBefore,
        'lossAfter': lossAfter,
        'datasetFingerprint': datasetFingerprint,
      };

  factory TrainingStats.fromJson(Map<String, dynamic> json) => TrainingStats(
        trainRuns: (json['trainRuns'] as num?)?.toInt() ?? 0,
        lastTrainedAtMillis: (json['lastTrainedAtMillis'] as num?)?.toInt(),
        trainedOnEvents: (json['trainedOnEvents'] as num?)?.toInt() ?? 0,
        userLabelledEvents: (json['userLabelledEvents'] as num?)?.toInt() ?? 0,
        lossBefore: (json['lossBefore'] as num?)?.toDouble(),
        lossAfter: (json['lossAfter'] as num?)?.toDouble(),
        // Absent on pre-guard v2 checkpoints → null → the next fine-tune runs
        // once (no baseline to compare against), then records a fingerprint.
        datasetFingerprint: (json['datasetFingerprint'] as num?)?.toInt(),
      );
}

/// Pure-Dart MLP (11 → 16 ReLU → 1 sigmoid) with SGD + binary cross
/// entropy — the personalised difficulty model. All
/// training and inference happens on device; the checkpoint is a JSON
/// weights file in app-private storage.
class DifficultyModel {
  final List<List<double>> _w1; // [hidden][input]
  final List<double> _b1;
  final List<double> _w2; // [hidden]
  double _b2;

  /// Fine-tune statistics. Mutable: the trainer replaces this
  /// after a fine-tune and it serializes with the weights in
  /// [toCheckpointJson]. A freshly-seeded or v1-loaded model reads
  /// [TrainingStats.untrained] — bootstrap-only, never fine-tuned.
  TrainingStats stats;

  DifficultyModel._(this._w1, this._b1, this._w2, this._b2,
      {this.stats = TrainingStats.untrained});

  /// He-initialised weights from a seeded RNG (deterministic tests).
  factory DifficultyModel.seeded(int seed) {
    final rng = math.Random(seed);
    final scale1 = math.sqrt(2.0 / difficultyFeatureCount);
    final scale2 = math.sqrt(2.0 / _hiddenUnits);
    double g() {
      // Box–Muller standard normal.
      final u1 = rng.nextDouble().clamp(1e-12, 1.0);
      final u2 = rng.nextDouble();
      return math.sqrt(-2 * math.log(u1)) * math.cos(2 * math.pi * u2);
    }

    return DifficultyModel._(
      List.generate(_hiddenUnits,
          (_) => List.generate(difficultyFeatureCount, (_) => g() * scale1)),
      List.filled(_hiddenUnits, 0),
      List.generate(_hiddenUnits, (_) => g() * scale2),
      0,
    );
  }

  /// Difficulty propensity in [0, 1].
  double predict(List<double> x) {
    final h = _hidden(x);
    return _sigmoid(_out(h));
  }

  List<double> _hidden(List<double> x) {
    final h = List<double>.filled(_hiddenUnits, 0);
    for (var j = 0; j < _hiddenUnits; j++) {
      var z = _b1[j];
      for (var i = 0; i < difficultyFeatureCount; i++) {
        z += _w1[j][i] * x[i];
      }
      h[j] = z > 0 ? z : 0;
    }
    return h;
  }

  double _out(List<double> h) {
    var z = _b2;
    for (var j = 0; j < _hiddenUnits; j++) {
      z += _w2[j] * h[j];
    }
    return z;
  }

  static double _sigmoid(double z) => 1 / (1 + math.exp(-z));

  /// One SGD pass over [samples]; returns the mean BCE loss before the
  /// updates of this pass.
  double trainEpoch(
    List<(List<double>, bool)> samples, {
    double learningRate = 0.05,
  }) {
    var lossSum = 0.0;
    for (final (x, label) in samples) {
      final y = label ? 1.0 : 0.0;
      final h = _hidden(x);
      final p = _sigmoid(_out(h));
      lossSum -= y * math.log(p.clamp(1e-12, 1.0)) +
          (1 - y) * math.log((1 - p).clamp(1e-12, 1.0));

      // Backprop: dL/dz_out = p - y.
      final dz = p - y;
      for (var j = 0; j < _hiddenUnits; j++) {
        final dh = h[j] > 0 ? _w2[j] * dz : 0.0;
        _w2[j] -= learningRate * dz * h[j];
        if (dh != 0) {
          for (var i = 0; i < difficultyFeatureCount; i++) {
            _w1[j][i] -= learningRate * dh * x[i];
          }
          _b1[j] -= learningRate * dh;
        }
      }
      _b2 -= learningRate * dz;
    }
    return lossSum / samples.length;
  }

  /// Takes [other]'s weights and statistics in place, so every holder of
  /// this instance predicts with them when deleting all data resets the model.
  void copyFrom(DifficultyModel other) {
    for (var j = 0; j < _w1.length; j++) {
      _w1[j].setAll(0, other._w1[j]);
    }
    _b1.setAll(0, other._b1);
    _w2.setAll(0, other._w2);
    _b2 = other._b2;
    stats = other.stats;
  }

  String toCheckpointJson() => jsonEncode({
        'version': difficultyModelVersion,
        'w1': _w1,
        'b1': _b1,
        'w2': _w2,
        'b2': _b2,
        'stats': stats.toJson(),
      });

  /// Accepts v2 (weights + `stats`) and v1 (weights only → the model loads
  /// with its weights intact and [TrainingStats.untrained], i.e. never
  /// fine-tuned). Any other version keeps the no-migration-path
  /// [StateError]: an unknown checkpoint fails loud rather than silently.
  /// Weights of another input width throw a [FormatException], which [DifficultyModelStore]
  /// answers with a fresh bootstrap.
  factory DifficultyModel.fromCheckpointJson(String json) {
    final map = jsonDecode(json) as Map<String, dynamic>;
    final version = map['version'] as int;
    if (version != 2 && version != 1) {
      throw StateError('no migration path for model checkpoint v$version');
    }
    List<double> vec(dynamic v) =>
        (v as List).map((e) => (e as num).toDouble()).toList();
    final w1 = (map['w1'] as List).map(vec).toList();
    final b1 = vec(map['b1']);
    final w2 = vec(map['w2']);
    if (w1.length != _hiddenUnits ||
        w1.any((row) => row.length != difficultyFeatureCount) ||
        b1.length != _hiddenUnits ||
        w2.length != _hiddenUnits) {
      throw FormatException('checkpoint weights do not match the '
          '$difficultyFeatureCount-wide input');
    }
    final rawStats = map['stats'];
    return DifficultyModel._(
      w1,
      b1,
      w2,
      (map['b2'] as num).toDouble(),
      stats: rawStats == null
          ? TrainingStats.untrained
          : TrainingStats.fromJson(rawStats as Map<String, dynamic>),
    );
  }
}
