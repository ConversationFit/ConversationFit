import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:conversationfit/features/analysis/noise_level.dart';
import 'package:conversationfit/features/learning/difficulty_model.dart';
import 'package:conversationfit/features/learning/difficulty_trainer.dart';
import 'package:conversationfit/features/learning/model_store.dart';
import 'package:conversationfit/features/storage/analysis_store.dart';

/// Privacy audit of the difficulty trainer ("Training data never includes raw
/// audio"): a fine-tune batch
/// SHALL contain only derived features — labels, SNR vectors, difficulty
/// flags — never PCM or transcript text. This audit assembles the exact batch
/// the trainer feeds the model and probes every sample, then confirms the
/// persisted checkpoint is weights + numeric stats only.
class _FfiBackend implements StoreBackend {
  @override
  Future<Database> open(
    String path, {
    required String password,
    required int version,
    required FutureOr<void> Function(Database, int) onCreate,
    required FutureOr<void> Function(Database, int, int) onUpgrade,
  }) {
    sqfliteFfiInit();
    return databaseFactoryFfi.openDatabase(
      path,
      options: OpenDatabaseOptions(
        version: version,
        onCreate: onCreate,
        onUpgrade: onUpgrade,
      ),
    );
  }
}

void main() {
  late Directory tmp;
  late AnalysisStore store;

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('difficulty_trainer_privacy');
    store = AnalysisStore(
      backend: _FfiBackend(),
      keyProvider: () async => 'audit-key',
      path: '${tmp.path}/analysis.db',
    );
    await store.open();
    // A realistic mix — detector rows plus a user-labelled one (which the
    // trainer oversamples). Every row is metadata-only by the store's own
    // model boundary; the batch derived from it must stay that way.
    var ts = 1000;
    for (final (rms, hard, src) in <(double?, bool, EventSource)>[
      (-20, true, EventSource.detector),
      (-40, false, EventSource.detector),
      (-25, true, EventSource.user),
      (null, false, EventSource.detector),
    ]) {
      await store.addEvent(AnalysisEvent(
        tsMillis: ts++,
        difficulty: hard,
        rmsDbfs: rms,
        freqSummaryDb: List<double>.generate(8, (i) => 5.0 + i * 6.0),
        source: src,
      ));
    }
  });

  tearDown(() async {
    await store.close();
    tmp.deleteSync(recursive: true);
  });

  test('every fine-tune batch sample is a bounded derived feature vector — '
      'no PCM, no transcript', () async {
    final events = await store.events();
    final batch = DifficultyTrainer.assembleBatch(events);

    expect(batch, isNotEmpty);
    for (final (features, label) in batch) {
      // Exactly the documented feature width — never a PCM-sized array. A
      // snippet is 16000+ samples; a feature vector is always 11.
      expect(features, hasLength(difficultyFeatureCount));
      // One-hot level prefix: exactly one 1.0 across the 3 level slots.
      final oneHot = features.sublist(0, NoiseLevel.values.length);
      expect(oneHot.where((v) => v == 1.0), hasLength(1));
      expect(oneHot.where((v) => v == 0.0),
          hasLength(NoiseLevel.values.length - 1));
      // Normalised SNR tail: every value finite and within [0, 1], no raw
      // dB, no PCM amplitude leaking through.
      for (final v in features.sublist(NoiseLevel.values.length)) {
        expect(v.isFinite, isTrue);
        expect(v, inInclusiveRange(0.0, 1.0));
      }
      // The label is a plain difficulty flag — the tuple type admits no
      // string, so a transcript can never ride along.
      expect(label, isA<bool>());
    }
  });

  test('the persisted checkpoint carries only weights and numeric stats',
      () async {
    final model = DifficultyModel.seeded(7);
    final modelStore = DifficultyModelStore('${tmp.path}/difficulty_model.json');
    await DifficultyTrainer.train(
      store: store,
      model: model,
      modelStore: modelStore,
    );

    final json = jsonDecode(File(modelStore.checkpointPath).readAsStringSync())
        as Map<String, dynamic>;
    // No field able to carry audio/transcript: exactly the documented keys.
    expect(json.keys.toSet(), {'version', 'w1', 'b1', 'w2', 'b2', 'stats'});
    // Weight arrays are fixed-shape (16×12, 16, 16) — nothing PCM-sized.
    expect((json['w1'] as List), hasLength(16));
    for (final row in (json['w1'] as List)) {
      expect((row as List), hasLength(difficultyFeatureCount));
    }
    // Every stats value is a number or null — never a string (transcript
    // probe): counts, timestamps, and losses only.
    final stats = json['stats'] as Map<String, dynamic>;
    for (final v in stats.values) {
      expect(v == null || v is num, isTrue,
          reason: 'stats must expose only counts/timestamps/losses');
    }
  });
}
