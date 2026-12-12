import 'dart:async';
import 'dart:io';

import 'package:conversationfit/features/comprehension/gemma_classifier.dart';
import 'package:conversationfit/features/comprehension/llm_model_config.dart';
import 'package:conversationfit/features/comprehension/llm_model_store.dart';
import 'package:flutter_gemma/flutter_gemma.dart';
import 'package:flutter_test/flutter_test.dart';

/// [GemmaClassifier.release] is the counterpart `warmUp()` never had. The
/// real memory it hands back (1.17 GB of Graphics on the OP6T) can only be
/// observed on device; what is testable on the host is that release is safe
/// on every path capture teardown can reach it from — including the paths
/// where no model was ever loaded, which is exactly when a careless
/// implementation would throw and abort the rest of `stop()`.
GemmaClassifier buildClassifier() => GemmaClassifier(
      spec: defaultLlmModel,
      store: LlmModelStore(),
      llmTextCall: (prompt) async => 'CLEAR',
    );

void main() {
  group('GemmaClassifier.release', () {
    test('is a no-op when no model was ever loaded', () async {
      await expectLater(buildClassifier().release(), completes);
    });

    test('is safe to call twice', () async {
      final classifier = buildClassifier();
      await classifier.release();
      await expectLater(classifier.release(), completes);
    });

    test('after warmUp on an injected classifier, release still completes',
        () async {
      // An injected llmTextCall short-circuits warmUp (no real model boots),
      // so this pins the ordering that stop() relies on: warm then release,
      // no throw either way.
      final classifier = buildClassifier();
      await classifier.warmUp();
      await expectLater(classifier.release(), completes);
    });

    test('classification still works after a release', () async {
      // release() clears the cached model future rather than latching a
      // "closed" flag, so the classifier stays reusable — start/stop/start
      // must not leave a permanently dead classifier behind.
      final classifier = buildClassifier();
      await classifier.release();
      expect(await classifier.classifyRaw('irgendein Satz'), 'CLEAR');
    });
  });

  group('GemmaClassifier.classifyRaw ordering', () {
    // Without an injected text call there is a real model to load, so the
    // warmUp/classify/release ordering is load-bearing. When it is violated
    // the failure has to name the ordering, not just report that something
    // was null.
    //
    // Only the before-warmUp case is tested. The after-release case reaches
    // the identical `_modelFuture == null` branch, and reaching it honestly
    // would mean warming a real model up first, which no host test can do.
    test('classifyRaw before warmUp throws a named StateError', () async {
      final classifier = GemmaClassifier(
        spec: defaultLlmModel,
        store: LlmModelStore(),
      );
      await expectLater(
        classifier.classifyRaw('irgendein Satz'),
        throwsA(isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('classifyRaw before warmUp / after release'),
        )),
      );
    });
  });

  group('GemmaClassifier.warmUp bounded load', () {
    late Directory dir;

    setUp(() {
      dir = Directory.systemTemp.createTempSync('gemma_load_test_');
      File('${dir.path}/${defaultLlmModel.fileName}')
          .writeAsBytesSync(const [0]);
    });

    tearDown(() => dir.deleteSync(recursive: true));

    GemmaClassifier withLoader(LlmModelLoader loader) => GemmaClassifier(
          spec: defaultLlmModel,
          store: LlmModelStore(supportDirResolver: () async => dir),
          loader: loader,
          loadTimeout: const Duration(milliseconds: 50),
        );

    test('a runtime that never answers fails within the timeout', () async {
      final classifier =
          withLoader((_, __) => Completer<InferenceModel>().future);
      await expectLater(
          classifier.warmUp(), throwsA(isA<LlmModelLoadException>()));
      await expectLater(classifier.release(), completes);
    });

    test('a runtime that throws fails with a load error', () async {
      final classifier =
          withLoader((_, __) async => throw StateError('no native library'));
      await expectLater(
        classifier.warmUp(),
        throwsA(isA<LlmModelLoadException>().having(
            (e) => e.reason, 'reason', contains('no native library'))),
      );
      await expectLater(classifier.release(), completes);
    });

    test('a GPU load that fails loads on the CPU', () async {
      final tried = <PreferredBackend>[];
      final model = _FakeModel();
      final classifier = withLoader((_, backend) async {
        tried.add(backend);
        if (backend == PreferredBackend.gpu) {
          throw Exception('Failed to create engine');
        }
        return model;
      });
      await classifier.warmUp();
      expect(tried, [PreferredBackend.gpu, PreferredBackend.cpu]);
      await classifier.release();
      expect(model.closed, isTrue);
    });

    test('a GPU load that works stays on the GPU', () async {
      final tried = <PreferredBackend>[];
      final classifier = withLoader((_, backend) async {
        tried.add(backend);
        return _FakeModel();
      });
      await classifier.warmUp();
      expect(tried, [PreferredBackend.gpu]);
    });
  });
}

/// An [InferenceModel] that only records [close].
class _FakeModel implements InferenceModel {
  bool closed = false;

  @override
  Future<void> close() async => closed = true;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      super.noSuchMethod(invocation);
}
