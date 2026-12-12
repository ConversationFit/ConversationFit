import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:conversationfit/features/analysis/noise_level.dart';
import 'package:conversationfit/features/learning/difficulty_model.dart';
import 'package:conversationfit/features/learning/model_store.dart';
import 'package:conversationfit/features/learning/synthetic_priors.dart';

void main() {
  group('feature vector', () {
    test('3 one-hot level + 8 normalised SNR components', () {
      final x = difficultyFeatures(NoiseLevel.moderate,
          [0.0, 15.0, 30.0, 45.0, 60.0, 75.0, -5.0, 30.0]);
      expect(x, hasLength(difficultyFeatureCount));
      expect(difficultyFeatureCount, 11);
      expect(x.sublist(0, 3), [0.0, 1.0, 0.0]);
      expect(x[3], 0.0);
      expect(x[7], 1.0); // 60 dB clamps to 1
      expect(x[8], 1.0); // 75 dB clamps to 1
      expect(x[9], 0.0); // negative clamps to 0
    });
  });

  group('bootstrap training', () {
    test('loss decreases and the priors are learned', () {
      final model = DifficultyModel.seeded(7);
      final data = SyntheticPriors(7).batch(2000);
      final losses = <double>[];
      for (var e = 0; e < DifficultyModelStore.bootstrapEpochs; e++) {
        losses.add(model.trainEpoch(data));
      }
      expect(losses.last, lessThan(losses.first),
          reason: 'training must reduce BCE loss');

      // The learned model must track the hand-set priors on held-out
      // deterministic probes: hard loud >> easy quiet.
      final hardLoud = model.predict(
          difficultyFeatures(NoiseLevel.loud, List.filled(8, 8.0)));
      final easyQuiet = model.predict(
          difficultyFeatures(NoiseLevel.quiet, List.filled(8, 45.0)));
      expect(hardLoud, greaterThan(0.6));
      expect(easyQuiet, lessThan(0.25));
      expect(hardLoud, greaterThan(easyQuiet + 0.3));
    });

    test('held-out accuracy against the generating priors', () {
      final model = DifficultyModel.seeded(7);
      model
        ..trainEpoch(SyntheticPriors(7).batch(2000))
        ..trainEpoch(SyntheticPriors(7).batch(2000));
      for (var e = 0; e < 28; e++) {
        model.trainEpoch(SyntheticPriors(7).batch(2000));
      }
      // Held-out set from a different seed; score against the prior
      // propensity (the recoverable signal), not the noisy Bernoulli draw.
      final holdout = SyntheticPriors(99).batch(500);
      var agree = 0;
      for (final (x, _) in holdout) {
        final level = NoiseLevel.values[x.sublist(0, 3).indexOf(1.0)];
        final snr = x.sublist(3).map((v) => v * 60.0).toList();
        final prior = SyntheticPriors.propensity(level, snr) >= 0.5;
        if ((model.predict(x) >= 0.5) == prior) agree++;
      }
      expect(agree / holdout.length, greaterThan(0.8),
          reason: 'model must recover the generating priors');
    });
  });

  group('checkpoint persistence', () {
    late Directory tmp;
    setUp(() => tmp = Directory.systemTemp.createTempSync('difficulty_model'));
    tearDown(() => tmp.deleteSync(recursive: true));

    test('bootstrap persists; restore reproduces inference exactly', () async {
      final store = DifficultyModelStore('${tmp.path}/model.json');
      final (trained, losses) = await store.loadOrBootstrap();
      expect(losses, isNotNull, reason: 'first run must bootstrap-train');
      expect(File(store.checkpointPath).existsSync(), isTrue);

      final probes = SyntheticPriors(1234).batch(50);
      final before = [for (final (x, _) in probes) trained.predict(x)];

      // "Process restart": load from disk only.
      final (restored, secondLosses) = await store.loadOrBootstrap();
      expect(secondLosses, isNull, reason: 'second run must load, not train');
      final after = [for (final (x, _) in probes) restored.predict(x)];
      expect(after, before,
          reason: 'restore round-trip must be inference-exact');
    });

    test('unknown checkpoint version fails loud', () {
      final file = File('${tmp.path}/model.json')
        ..writeAsStringSync('{"version": 99}');
      expect(() => DifficultyModel.fromCheckpointJson(file.readAsStringSync()),
          throwsStateError);
    });

    test('a corrupt/partial checkpoint recovers by re-bootstrapping instead of '
        'bricking every surface', () async {
      // A half-written file — an interrupted save, disk corruption, or
      // tampering: valid-looking prefix, invalid JSON. loadOrBootstrap must
      // recover rather than throw out of AnalysisService.production().
      final store = DifficultyModelStore('${tmp.path}/model.json');
      File(store.checkpointPath)
          .writeAsStringSync('{"version": 2, "w1": [[0.1, 0.2');

      final (model, losses) = await store.loadOrBootstrap();
      expect(losses, isNotNull,
          reason: 'a corrupt checkpoint must recover by bootstrap-training');
      // The bad file was atomically republished as a valid v2 checkpoint that
      // reloads cleanly.
      final resaved = jsonDecode(File(store.checkpointPath).readAsStringSync())
          as Map<String, dynamic>;
      expect(resaved['version'], 2);
      final reloaded = DifficultyModel.fromCheckpointJson(
          File(store.checkpointPath).readAsStringSync());
      final probe = difficultyFeatures(NoiseLevel.loud, List.filled(8, 8.0));
      expect(reloaded.predict(probe), model.predict(probe));
    });

    test('a checkpoint of the old 12-wide input resets to a fresh bootstrap',
        () async {
      // The 0.2.6 environment model: 16 hidden rows of 12 inputs, fine-tuned.
      final store = DifficultyModelStore('${tmp.path}/model.json');
      File(store.checkpointPath).writeAsStringSync(jsonEncode({
        'version': 2,
        'w1': List.generate(16, (_) => List.filled(12, 0.1)),
        'b1': List.filled(16, 0.0),
        'w2': List.filled(16, 0.1),
        'b2': 0.0,
        'stats': const TrainingStats(trainRuns: 3, datasetFingerprint: 42)
            .toJson(),
      }));
      expect(
          () => DifficultyModel.fromCheckpointJson(
              File(store.checkpointPath).readAsStringSync()),
          throwsFormatException);

      final (model, losses) = await store.loadOrBootstrap();
      expect(losses, isNotNull, reason: 'the old width must bootstrap');
      expect(model.stats.hasTrained, isFalse);
      // Bootstrapped from the per-level priors: loud above quiet.
      expect(
          model.predict(
              difficultyFeatures(NoiseLevel.loud, List.filled(8, 20.0))),
          greaterThan(model.predict(
              difficultyFeatures(NoiseLevel.quiet, List.filled(8, 20.0)))));
      // Saved over the old file at the new width, so it loads cleanly.
      final (reloaded, again) = await store.loadOrBootstrap();
      expect(again, isNull);
      final probe =
          difficultyFeatures(NoiseLevel.moderate, List.filled(8, 30.0));
      expect(reloaded.predict(probe), model.predict(probe));
    });

    test('an unknown checkpoint version still fails loud through '
        'loadOrBootstrap — never silently discarded', () {
      final store = DifficultyModelStore('${tmp.path}/model.json');
      File(store.checkpointPath).writeAsStringSync('{"version": 99}');
      expect(store.loadOrBootstrap, throwsStateError);
    });
  });

  // Checkpoint v2 (+ stats) and the v1 migration path.
  group('checkpoint v2 + training stats', () {
    test('v2 round-trip preserves weights AND stats', () {
      final model = DifficultyModel.seeded(3);
      final probes = SyntheticPriors(555).batch(20);
      const stats = TrainingStats(
        trainRuns: 4,
        lastTrainedAtMillis: 1720000000000,
        trainedOnEvents: 87,
        userLabelledEvents: 12,
        lossBefore: 0.61,
        lossAfter: 0.42,
      );
      model.stats = stats;

      final json = model.toCheckpointJson();
      expect((jsonDecode(json) as Map)['version'], difficultyModelVersion);
      expect(difficultyModelVersion, 2);

      final restored = DifficultyModel.fromCheckpointJson(json);
      expect([for (final (x, _) in probes) restored.predict(x)],
          [for (final (x, _) in probes) model.predict(x)],
          reason: 'weights must round-trip inference-exact');
      expect(restored.stats.trainRuns, 4);
      expect(restored.stats.lastTrainedAtMillis, 1720000000000);
      expect(restored.stats.trainedOnEvents, 87);
      expect(restored.stats.userLabelledEvents, 12);
      expect(restored.stats.lossBefore, 0.61);
      expect(restored.stats.lossAfter, 0.42);
      expect(restored.stats.hasTrained, isTrue);
    });

    test('a v1 (weights-only) checkpoint loads with weights intact and '
        'never-fine-tuned stats', () {
      // A genuine v1 fixture: the pre-stats schema — weights, no `stats`.
      final seed = DifficultyModel.seeded(7);
      final rawV1 = jsonDecode(seed.toCheckpointJson()) as Map<String, dynamic>
        ..['version'] = 1
        ..remove('stats');
      final v1Json = jsonEncode(rawV1);

      final loaded = DifficultyModel.fromCheckpointJson(v1Json);
      final probes = SyntheticPriors(42).batch(20);
      expect([for (final (x, _) in probes) loaded.predict(x)],
          [for (final (x, _) in probes) seed.predict(x)],
          reason: 'v1 weights must load intact');
      expect(loaded.stats.trainRuns, 0);
      expect(loaded.stats.hasTrained, isFalse);
      expect(loaded.stats.lastTrainedAtMillis, isNull);
      expect(loaded.stats.lossBefore, isNull);

      // The next save re-emits v2 with the stats block.
      final resaved = jsonDecode(loaded.toCheckpointJson()) as Map;
      expect(resaved['version'], 2);
      expect(resaved.containsKey('stats'), isTrue);
    });
  });

  group('benchmark artefact', () {
    test('emit ap2_learning.json with host-vm metrics', () async {
      final tmp = Directory.systemTemp.createTempSync('ap2_learning');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final store = DifficultyModelStore('${tmp.path}/model.json');

      final sw = Stopwatch()..start();
      final (model, losses) = await store.loadOrBootstrap();
      sw.stop();
      final trainMs = sw.elapsedMilliseconds;

      final probes = SyntheticPriors(1234).batch(1000);
      final swInfer = Stopwatch()..start();
      for (final (x, _) in probes) {
        model.predict(x);
      }
      swInfer.stop();

      final Map<String, dynamic> out = {
        'schema_version': '1',
        'benchmark': 'ap2_learning',
        'model': 'pure-dart MLP 11-16-1 (ADR 0006)',
        'device': {
          'model': 'host-vm',
          'os': Platform.operatingSystem,
          'app_version': '0.2.0-dev',
        },
        'bootstrap': {
          'samples': DifficultyModelStore.bootstrapSamples,
          'epochs': DifficultyModelStore.bootstrapEpochs,
          'loss_first': losses!.first,
          'loss_last': losses.last,
          'train_ms': trainMs,
        },
        'checkpoint_bytes': File(store.checkpointPath).lengthSync(),
        'infer_us_per_sample':
            swInfer.elapsedMicroseconds / probes.length,
      };
      // Carry over a prior on-device run's block so host-suite
      // regeneration doesn't clobber it.
      final priorFile = File('benchmarks/ap2_learning.json');
      if (priorFile.existsSync()) {
        try {
          final prior =
              jsonDecode(priorFile.readAsStringSync()) as Map<String, dynamic>;
          if (prior.containsKey('device_run')) {
            out['device_run'] = prior['device_run'];
          }
        } catch (_) {
          // Prior file missing/unparseable — nothing to carry over.
        }
      }
      priorFile.writeAsStringSync(
          const JsonEncoder.withIndent('  ').convert(out));
      expect(losses.last, lessThan(losses.first));
    });
  });
}
