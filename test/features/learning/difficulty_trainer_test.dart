import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:conversationfit/features/analysis/noise_level.dart';
import 'package:conversationfit/features/learning/difficulty_model.dart';
import 'package:conversationfit/features/learning/difficulty_trainer.dart';
import 'package:conversationfit/features/learning/model_store.dart';
import 'package:conversationfit/features/learning/synthetic_priors.dart';
import 'package:conversationfit/features/storage/analysis_store.dart';

/// FFI [StoreBackend] for host-VM tests — plain sqlite3, no SQLCipher native
/// lib (same pattern as the other storage/analysis host tests).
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

Future<AnalysisStore> _openStore(Directory dir) async {
  final store = AnalysisStore(
    backend: _FfiBackend(),
    keyProvider: () async => 'trainer-test-key',
    path: '${dir.path}/analysis.db',
  );
  await store.open();
  return store;
}

/// A stored level that maps to each [NoiseLevel].
const _rmsOf = {
  NoiseLevel.quiet: -50.0,
  NoiseLevel.moderate: -40.0,
  NoiseLevel.loud: -20.0,
};

/// Seeds [n] detector events drawn from the same hand-set priors the
/// bootstrap uses — realistic, prior-consistent event shapes for the
/// loss/determinism tests.
Future<void> _seedPriorEvents(
  AnalysisStore store, {
  required int n,
  required int seed,
}) async {
  final rng = math.Random(seed);
  var ts = 1000;
  for (var i = 0; i < n; i++) {
    final level = NoiseLevel.values[rng.nextInt(NoiseLevel.values.length)];
    final snr = List<double>.generate(8, (_) => 5 + 45 * rng.nextDouble());
    final label = rng.nextDouble() < SyntheticPriors.propensity(level, snr);
    await store.addEvent(AnalysisEvent(
      tsMillis: ts,
      difficulty: label,
      rmsDbfs: _rmsOf[level],
      freqSummaryDb: snr,
    ));
    ts += 1000;
  }
}

final _fixedNow = DateTime.utc(2100, 1, 10, 3);

void main() {
  late Directory tmp;

  setUp(() => tmp = Directory.systemTemp.createTempSync('difficulty_trainer'));
  tearDown(() => tmp.deleteSync(recursive: true));

  test('fine-tune reduces BCE loss over the real events', () async {
    final store = await _openStore(tmp);
    addTearDown(store.close);
    await _seedPriorEvents(store, n: 150, seed: 4);

    final model = DifficultyModel.seeded(11);
    final modelStore = DifficultyModelStore('${tmp.path}/model.json');

    final outcome = await DifficultyTrainer.train(
      store: store,
      model: model,
      modelStore: modelStore,
      clock: () => _fixedNow,
    );

    expect(outcome, isNotNull);
    expect(outcome!.stats.lossAfter, lessThan(outcome.stats.lossBefore!),
        reason: 'fine-tune must reduce loss on the events it trained over');
    expect(outcome.stats.trainRuns, 1);
    expect(outcome.stats.trainedOnEvents, 150);
    expect(outcome.stats.lastTrainedAtMillis,
        _fixedNow.millisecondsSinceEpoch);
    // The checkpoint on disk carries the new stats (v2).
    expect(File(modelStore.checkpointPath).existsSync(), isTrue);
    final persisted =
        DifficultyModel.fromCheckpointJson(File(modelStore.checkpointPath)
            .readAsStringSync());
    expect(persisted.stats.trainRuns, 1);
  });

  test('user-labelled events are oversampled ×3 — the weighting changes the '
      'learned decision', () async {
    // Same conflict every run: 5 detector events say HARD at feature vector
    // V, 3 more say EASY at V. When the 3 EASY events are user-sourced they
    // count ×3 (9 easy vs 5 hard → the model leans easy); as detector events
    // they count once (5 hard vs 3 easy → it leans hard). Comparing the two
    // isolates the oversampling from every absolute-magnitude concern.
    final v = List<double>.filled(8, 18.0);
    final probe = difficultyFeatures(NoiseLevel.loud, v);

    Future<double> propensityWhenConflictIs(EventSource conflictSource) async {
      final dir = Directory('${tmp.path}/${conflictSource.label}')
        ..createSync();
      final store = await _openStore(dir);
      addTearDown(store.close);
      var ts = 1000;
      for (var i = 0; i < 5; i++) {
        await store.addEvent(AnalysisEvent(
          tsMillis: ts++,
          difficulty: true, // HARD
          rmsDbfs: -20,
          freqSummaryDb: v,
        ));
      }
      for (var i = 0; i < 3; i++) {
        await store.addEvent(AnalysisEvent(
          tsMillis: ts++,
          difficulty: false, // EASY — the conflicting label
          rmsDbfs: -20,
          freqSummaryDb: v,
          source: conflictSource,
        ));
      }
      final model = DifficultyModel.seeded(21);
      await DifficultyTrainer.train(
        store: store,
        model: model,
        modelStore: DifficultyModelStore('${dir.path}/model.json'),
        clock: () => _fixedNow,
      );
      return model.predict(probe);
    }

    final userWeighted = await propensityWhenConflictIs(EventSource.user);
    final detectorWeighted =
        await propensityWhenConflictIs(EventSource.detector);
    expect(userWeighted, lessThan(detectorWeighted),
        reason: 'oversampled user EASY labels must pull the propensity down '
            'below the detector-only weighting');
  });

  test('replay batch preserves a prior-only level while the fine-tuned '
      'one moves toward the labels', () async {
    // A bootstrapped model carries the hand-set priors. We then fine-tune on
    // loud events whose USER labels contradict those priors (acoustically
    // hard, labelled EASY) and assert: the loud propensity moves toward the
    // labels, while quiet, which has no events of its own, stays within
    // a documented tolerance of its bootstrap value (the synthetic-prior replay
    // batch is the regularizer against catastrophic forgetting).
    final modelStore = DifficultyModelStore('${tmp.path}/model.json');
    final (model, _) = await modelStore.loadOrBootstrap();

    final hardSnr = List<double>.filled(8, 8.0); // low speech-band SNR
    final restProbe = difficultyFeatures(NoiseLevel.loud, hardSnr);
    final telProbe =
        difficultyFeatures(NoiseLevel.quiet, List<double>.filled(8, 30.0));
    final restBefore = model.predict(restProbe);
    final telBefore = model.predict(telProbe);

    final store = await _openStore(tmp);
    addTearDown(store.close);
    for (var i = 0; i < 80; i++) {
      await store.addEvent(AnalysisEvent(
        tsMillis: 1000 + i,
        difficulty: false, // EASY, contradicts the hard-loud prior
        rmsDbfs: -20,
        freqSummaryDb: hardSnr,
        source: EventSource.user,
      ));
    }

    await DifficultyTrainer.train(
      store: store,
      model: model,
      modelStore: modelStore,
      clock: () => _fixedNow,
    );

    final restAfter = model.predict(restProbe);
    final telAfter = model.predict(telProbe);
    expect(restAfter, lessThan(restBefore - 0.1),
        reason: 'the fine-tuned level must move toward the labels');
    expect((telAfter - telBefore).abs(), lessThan(0.15),
        reason: 'a prior-only level must stay within tolerance: the '
            'replay batch prevents catastrophic forgetting');
  });

  test('zero events is a no-op: returns null and writes no checkpoint',
      () async {
    final store = await _openStore(tmp);
    addTearDown(store.close);

    final model = DifficultyModel.seeded(7);
    final modelStore = DifficultyModelStore('${tmp.path}/model.json');
    await modelStore.save(model); // a pre-existing (bootstrap) checkpoint
    final before = File(modelStore.checkpointPath).readAsStringSync();

    final outcome = await DifficultyTrainer.train(
      store: store,
      model: model,
      modelStore: modelStore,
    );

    expect(outcome, isNull);
    expect(model.stats.hasTrained, isFalse);
    expect(File(modelStore.checkpointPath).readAsStringSync(), before,
        reason: 'a zero-event fine-tune must leave the checkpoint untouched');
  });

  // The two gated paths are
  // not equivalent as training data: a speech-gated window held no speech, so
  // difficulty=false is a genuine acoustic true negative the
  // model can learn from; a
  // reliability-gated window DID carry speech and could not be judged, so its
  // difficulty=false is the absence of a verdict, not a negative label.
  group('reliability-gated events are not training data', () {
    AnalysisEvent gated(int ts, GateReason? reason) => AnalysisEvent(
          id: ts,
          tsMillis: ts,
          difficulty: false,
          rmsDbfs: -20,
          freqSummaryDb: List<double>.filled(8, 18.0),
          gateReason: reason,
        );

    test('trainableEvents drops only the reliability-gated ones', () {
      final events = [
        gated(1000, null),
        gated(2000, GateReason.speechGated),
        gated(3000, GateReason.transcriptUnreliable),
        gated(4000, GateReason.speechGated),
      ];
      final trainable = DifficultyTrainer.trainableEvents(events);
      expect(trainable.map((e) => e.tsMillis), [1000, 2000, 4000]);
      expect(trainable.map((e) => e.gateReason),
          isNot(contains(GateReason.transcriptUnreliable)));
    });

    test('train covers the trainable set only, in batch and in stats',
        () async {
      final store = await _openStore(tmp);
      addTearDown(store.close);
      await _seedPriorEvents(store, n: 40, seed: 9);
      for (var i = 0; i < 12; i++) {
        await store.addEvent(AnalysisEvent(
          tsMillis: 900000 + i,
          difficulty: false,
          rmsDbfs: -20,
          freqSummaryDb: List<double>.filled(8, 18.0),
          gateReason: GateReason.transcriptUnreliable,
        ));
      }
      // Four speech-gated events stay in: they are true negatives.
      for (var i = 0; i < 4; i++) {
        await store.addEvent(AnalysisEvent(
          tsMillis: 950000 + i,
          difficulty: false,
          rmsDbfs: -50,
          freqSummaryDb: List<double>.filled(8, 30.0),
          gateReason: GateReason.speechGated,
        ));
      }
      expect(await store.count(), 56);

      final outcome = await DifficultyTrainer.train(
        store: store,
        model: DifficultyModel.seeded(13),
        modelStore: DifficultyModelStore('${tmp.path}/model.json'),
        clock: () => _fixedNow,
      );

      expect(outcome, isNotNull);
      // 40 classified + 4 speech-gated; the 12 reliability-gated are absent.
      expect(outcome!.stats.trainedOnEvents, 44);
      expect(
        DifficultyTrainer.assembleBatch(
                DifficultyTrainer.trainableEvents(await store.events()))
            .length,
        lessThan(
            DifficultyTrainer.assembleBatch(await store.events()).length),
        reason: 'the filtered batch must be smaller than the unfiltered one',
      );
    });

    test('a store of only reliability-gated events makes train a no-op',
        () async {
      final store = await _openStore(tmp);
      addTearDown(store.close);
      for (var i = 0; i < 6; i++) {
        await store.addEvent(AnalysisEvent(
          tsMillis: 1000 + i,
          difficulty: false,
          rmsDbfs: -20,
          freqSummaryDb: List<double>.filled(8, 18.0),
          gateReason: GateReason.transcriptUnreliable,
        ));
      }

      final model = DifficultyModel.seeded(7);
      final modelStore = DifficultyModelStore('${tmp.path}/model.json');
      await modelStore.save(model);
      final before = File(modelStore.checkpointPath).readAsStringSync();

      final outcome = await DifficultyTrainer.train(
        store: store,
        model: model,
        modelStore: modelStore,
      );

      expect(outcome, isNull);
      expect(model.stats.hasTrained, isFalse);
      expect(File(modelStore.checkpointPath).readAsStringSync(), before);
    });

    test('a pre-v3 row (no gate reason) still trains, so no history changes',
        () async {
      final events = [gated(1000, null), gated(2000, null)];
      expect(DifficultyTrainer.trainableEvents(events), events);
      // And the persisted fingerprint over such rows is untouched by this
      // change, so no spurious fine-tune fires at the next launch.
      expect(DifficultyTrainer.datasetFingerprint(events),
          DifficultyTrainer.datasetFingerprint(
              DifficultyTrainer.trainableEvents(events)));
    });
  });

  test('deterministic: two identical runs produce identical weights and stats',
      () async {
    Future<(DifficultyModel, TrainOutcome)> runOnce(String tag) async {
      final dir = Directory('${tmp.path}/$tag')..createSync();
      final store = await _openStore(dir);
      addTearDown(store.close);
      await _seedPriorEvents(store, n: 120, seed: 5);
      final model = DifficultyModel.seeded(9);
      final outcome = await DifficultyTrainer.train(
        store: store,
        model: model,
        modelStore: DifficultyModelStore('${dir.path}/model.json'),
        clock: () => _fixedNow,
      );
      return (model, outcome!);
    }

    final (m1, o1) = await runOnce('run1');
    final (m2, o2) = await runOnce('run2');

    final probes = SyntheticPriors(1234).batch(50);
    expect([for (final (x, _) in probes) m1.predict(x)],
        [for (final (x, _) in probes) m2.predict(x)],
        reason: 'a fixed replay seed + fixed shuffle must be reproducible');
    expect(o1.stats.lossBefore, o2.stats.lossBefore);
    expect(o1.stats.lossAfter, o2.stats.lossAfter);
  });

  test('re-running over an unchanged event set is a no-op — weights and '
      'checkpoint untouched, no compounding', () async {
    final store = await _openStore(tmp);
    addTearDown(store.close);
    await _seedPriorEvents(store, n: 60, seed: 8);

    final model = DifficultyModel.seeded(13);
    final modelStore = DifficultyModelStore('${tmp.path}/model.json');
    final probes = SyntheticPriors(1234).batch(40);

    final first = await DifficultyTrainer.train(
      store: store,
      model: model,
      modelStore: modelStore,
      clock: () => _fixedNow,
    );
    expect(first, isNotNull);
    expect(model.stats.trainRuns, 1);
    final afterFirst = [for (final (x, _) in probes) model.predict(x)];
    final checkpointAfterFirst =
        File(modelStore.checkpointPath).readAsStringSync();

    // Nothing changed in the store — a second fine-tune would only compound
    // SGD from the already-adapted weights and drop the reported loss on zero
    // new information. The guard must make it a no-op.
    final second = await DifficultyTrainer.train(
      store: store,
      model: model,
      modelStore: modelStore,
      clock: () => _fixedNow,
    );
    expect(second, isNull, reason: 'no new events → no fine-tune, no write');
    expect(model.stats.trainRuns, 1,
        reason: 'the guard must not increment train runs on unchanged data');
    expect([for (final (x, _) in probes) model.predict(x)], afterFirst,
        reason: 'weights must not drift when re-training on unchanged data');
    expect(File(modelStore.checkpointPath).readAsStringSync(),
        checkpointAfterFirst,
        reason: 'a no-op fine-tune must leave the checkpoint byte-identical');
  });

  test('a new event since the last fine-tune re-enables training', () async {
    final store = await _openStore(tmp);
    addTearDown(store.close);
    await _seedPriorEvents(store, n: 60, seed: 8);

    final model = DifficultyModel.seeded(13);
    final modelStore = DifficultyModelStore('${tmp.path}/model.json');

    await DifficultyTrainer.train(
      store: store,
      model: model,
      modelStore: modelStore,
      clock: () => _fixedNow,
    );
    expect(model.stats.trainRuns, 1);

    // A single fresh labelled event changes the dataset fingerprint, so the
    // guard lets learning resume — it must never wedge the loop shut.
    await store.addEvent(AnalysisEvent(
      tsMillis: 999999,
      difficulty: true,
      rmsDbfs: -20,
      freqSummaryDb: List<double>.filled(8, 8.0),
      source: EventSource.user,
    ));

    final again = await DifficultyTrainer.train(
      store: store,
      model: model,
      modelStore: modelStore,
      clock: () => _fixedNow,
    );
    expect(again, isNotNull, reason: 'changed data must retrain');
    expect(model.stats.trainRuns, 2);
    expect(model.stats.trainedOnEvents, 61);
  });

  test('two concurrent fine-tunes over the same events collapse to one and '
      'leave a valid (non-interleaved) checkpoint', () async {
    final store = await _openStore(tmp);
    addTearDown(store.close);
    await _seedPriorEvents(store, n: 40, seed: 3);

    final model = DifficultyModel.seeded(5);
    final modelStore = DifficultyModelStore('${tmp.path}/model.json');

    // The capture-stop hook and "Train now" can both reach train() on the same
    // model/store. Fire two at once: the guard collapses them to a single
    // fine-tune, and the atomic save guarantees the file is never a truncated
    // or interleaved half-write of two overlapping saves.
    await Future.wait([
      DifficultyTrainer.train(
        store: store,
        model: model,
        modelStore: modelStore,
        clock: () => _fixedNow,
      ),
      DifficultyTrainer.train(
        store: store,
        model: model,
        modelStore: modelStore,
        clock: () => _fixedNow,
      ),
    ]);

    expect(model.stats.trainRuns, 1,
        reason: 'overlapping runs on an unchanged event set must not compound');
    final loaded = DifficultyModel.fromCheckpointJson(
        File(modelStore.checkpointPath).readAsStringSync());
    expect(loaded.stats.trainRuns, 1,
        reason: 'the persisted checkpoint must be complete and parseable');
  });

  test(
      'datasetFingerprint is a pure content function, stable across runs '
      '(pinned constant)', () {
    // The fingerprint is PERSISTED in the checkpoint and compared after app
    // restarts, so it must never be a run-seeded hash (`Object.hashAll` is
    // not guaranteed stable between program executions). The pinned value
    // is the contract: change the algorithm deliberately → update the pin —
    // a checkpoint from the previous build then triggers exactly one
    // legitimate retrain, the accepted migration cost.
    final fixture = [
      AnalysisEvent(
        id: 1,
        tsMillis: 1000,
        difficulty: true,
        rmsDbfs: -20,
        freqSummaryDb: const [10.0, 11.1, 12.2, 13.3, 14.4, 15.5, 16.6, 17.7],
        source: EventSource.detector,
      ),
      AnalysisEvent(
        id: 2,
        tsMillis: 2000,
        difficulty: false,
        rmsDbfs: -50,
        freqSummaryDb: const [20.0, 21.0, 22.0, 23.0, 24.0, 25.0, 26.0, 27.0],
        source: EventSource.user,
      ),
    ];
    final fp = DifficultyTrainer.datasetFingerprint(fixture);
    // Purity: an identically-valued but separately constructed list agrees.
    expect(DifficultyTrainer.datasetFingerprint(List.of(fixture)), fp);
    // Content-sensitivity: any training-relevant field change moves it.
    final flipped = [
      fixture.first,
      AnalysisEvent(
        id: 2,
        tsMillis: 2000,
        difficulty: true, // label flipped
        rmsDbfs: -50,
        freqSummaryDb: const [20.0, 21.0, 22.0, 23.0, 24.0, 25.0, 26.0, 27.0],
        source: EventSource.user,
      ),
    ];
    expect(DifficultyTrainer.datasetFingerprint(flipped), isNot(fp));
    // Cross-run stability pin (computed once from the FNV-1a algorithm).
    expect(fp, 451650930397587037);
  });

  // The stored level picks the
  // one-hot, never the stored environment label; no level reads moderate.
  test('assembleBatch feeds the measured level, moderate without one', () {
    final batch = DifficultyTrainer.assembleBatch([
      AnalysisEvent(
        tsMillis: 1,
        difficulty: true,
        rmsDbfs: -20,
        freqSummaryDb: List<double>.filled(8, 20),
      ),
      AnalysisEvent(
        tsMillis: 2,
        difficulty: true,
        freqSummaryDb: List<double>.filled(8, 30),
      ),
    ]);
    final features = batch.map((s) => s.$1).toList();
    List<double> at(NoiseLevel level, double snr) =>
        difficultyFeatures(level, List.filled(8, snr));
    expect(features, contains(equals(at(NoiseLevel.loud, 20))));
    expect(features, contains(equals(at(NoiseLevel.moderate, 30))));
  });
}
