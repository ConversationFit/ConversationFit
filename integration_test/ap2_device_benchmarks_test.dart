import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'package:conversationfit/features/learning/model_store.dart';
import 'package:conversationfit/features/learning/synthetic_priors.dart';

/// On-device learning benchmark runner: re-runs the learning bootstrap
/// benchmark (difficulty_model_test.dart's "benchmark artefact" group) on
/// the real device, with the same measurement protocol as the host-VM
/// suite. `flutter test integration_test` uninstalls the
/// app afterwards, so anything written to on-device storage would be lost —
/// results go out over stdout instead, chunked behind `AP2CHUNK|...` marker
/// lines for the orchestrator to reassemble into the `device_run` key of
/// `benchmarks/ap2_learning.json`.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  final device = {
    'model': const String.fromEnvironment('DEVICE_MODEL',
        defaultValue: 'unknown-device'),
    'os': 'android',
    'os_version': Platform.operatingSystemVersion,
    'app_version': '0.2.0-dev',
  };

  testWidgets(
      'Learning device benchmark (mirrors benchmark artefact group)',
      (tester) async {
    // Same bootstrap protocol as DifficultyModelStore.loadOrBootstrap: 30
    // epochs x 2000 samples, seed 7 (bootstrapEpochs / bootstrapSamples /
    // bootstrapSeed) — a fresh checkpoint path always trains from scratch.
    final tmp = Directory.systemTemp.createTempSync('ap2_learning_device');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final store = DifficultyModelStore('${tmp.path}/model.json');

    final sw = Stopwatch()..start();
    final (model, losses) = await store.loadOrBootstrap();
    sw.stop();
    final trainMs = sw.elapsedMilliseconds;

    // Same inference probe set as the host benchmark artefact test.
    final probes = SyntheticPriors(1234).batch(1000);
    final swInfer = Stopwatch()..start();
    for (final (x, _) in probes) {
      model.predict(x);
    }
    swInfer.stop();

    emitJson('LEARN', {
      'schema_version': '1',
      'benchmark': 'ap2_learning_device',
      'model': 'pure-dart MLP 11-16-1 (ADR 0006)',
      'device': device,
      'bootstrap': {
        'samples': DifficultyModelStore.bootstrapSamples,
        'epochs': DifficultyModelStore.bootstrapEpochs,
        'loss_first': losses!.first,
        'loss_last': losses.last,
        'train_ms': trainMs,
      },
      'checkpoint_bytes': File(store.checkpointPath).lengthSync(),
      'infer_us_per_sample': swInfer.elapsedMicroseconds / probes.length,
    });
  });
}

/// Chunked stdout transport: the device gets uninstalled after `flutter
/// test integration_test`, so files written on-device would be lost — these
/// `AP2CHUNK|<tag>|<i>|<n>|<piece>` lines (plain `print`, not `debugPrint`,
/// which batches/truncates) are the only channel back to the host. `i` is
/// 0-based; `n` is the total chunk count for `tag`.
void emitJson(String tag, Map<String, dynamic> data) {
  final encoded = jsonEncode(data);
  const chunkSize = 700;
  final n = (encoded.length / chunkSize).ceil();
  for (var i = 0; i < n; i++) {
    final start = i * chunkSize;
    final end =
        (start + chunkSize < encoded.length) ? start + chunkSize : encoded.length;
    // ignore: avoid_print
    print('AP2CHUNK|$tag|$i|$n|${encoded.substring(start, end)}');
  }
}
