import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_gemma/flutter_gemma.dart';

import 'llm_model_config.dart';
import 'llm_model_store.dart';
import 'prompts.dart';

/// Function shape for the lowest-level call into the on-device LLM:
/// given a prompt, return the raw model output. Tests inject a fake;
/// production binds to a flutter_gemma session per call.
typedef LlmTextCall = Future<String> Function(String prompt);

/// Loads a staged model file into the on-device runtime on [backend].
/// Production binds to flutter_gemma; tests inject one that hangs or throws.
typedef LlmModelLoader = Future<InferenceModel> Function(
    String path, PreferredBackend backend);

/// Thrown by [GemmaClassifier.warmUp] when the staged model does not load
/// into the runtime: the runtime call failed, or it did not answer within
/// [GemmaClassifier.defaultLoadTimeout]. Staging (download or copy) is not
/// part of it.
class LlmModelLoadException implements Exception {
  final String reason;
  const LlmModelLoadException(this.reason);

  @override
  String toString() => 'LlmModelLoadException: $reason';
}

/// Production LLM classifier bound to flutter_gemma + Gemma 4 E2B.
/// Stages the model file via [LlmModelStore], installs
/// it into the flutter_gemma runtime, then per-classify call:
///   session = model.createSession()
///   session.addQueryChunk(Message.text(prompt))
///   session.getResponse()
///   session.close()
class GemmaClassifier {
  final LlmModelSpec _spec;
  final LlmModelStore _store;
  final LlmTextCall? _injectedCall;

  final LlmModelLoader? _loader;
  final Duration _loadTimeout;
  Future<InferenceModel>? _modelFuture;

  GemmaClassifier({
    required LlmModelSpec spec,
    required LlmModelStore store,
    LlmTextCall? llmTextCall,
    @visibleForTesting LlmModelLoader? loader,
    Duration loadTimeout = defaultLoadTimeout,
  })  : _spec = spec,
        _store = store,
        _injectedCall = llmTextCall,
        _loader = loader,
        _loadTimeout = loadTimeout;

  /// Ceiling on loading the staged model into the runtime. A cold load
  /// measured 9.7 s on the reference phone; 60 s leaves room for a slow
  /// device while a runtime that cannot run here (no native library for the
  /// CPU, as on an x86_64 emulator) fails start instead of hanging it.
  /// Staging is not bounded: a first start may download the file.
  static const Duration defaultLoadTimeout = Duration(seconds: 60);

  /// Stage the model and load it into flutter_gemma's runtime. Safe to
  /// call multiple times; only the first call pays the load cost.
  ///
  /// [onDownload] hears the model download's progress when staging has to
  /// download it (see [LlmModelStore.ensureStaged]); only the call that
  /// starts the boot reports.
  Future<void> warmUp(
      {void Function(int received, int? total)? onDownload}) async {
    if (_injectedCall != null) return;
    _modelFuture ??= _bootRealModel(onDownload);
    await _modelFuture;
  }

  /// flutter_gemma refuses install/create calls until its service registry
  /// is initialized once per process; without this the first real-model
  /// boot throws StateError (caught on device).
  static bool _pluginInitialized = false;

  Future<InferenceModel> _bootRealModel(
      void Function(int received, int? total)? onDownload) async {
    final path = await _store.ensureStaged(_spec, onDownload: onDownload);
    final load = _loadGpuThenCpu(_loader ?? _loadIntoRuntime, path);
    try {
      return await load.timeout(_loadTimeout);
    } on TimeoutException {
      // Abandoned, not cancelled: a load that lands late is closed again so
      // it holds no device memory nobody can release.
      unawaited(load.then((m) => m.close()).catchError((Object _) {}));
      throw LlmModelLoadException(
          'no answer from the runtime within ${_loadTimeout.inSeconds} s');
    } catch (e) {
      throw LlmModelLoadException('$e');
    }
  }

  /// Loads on the GPU; when the GPU load fails (a GPU whose driver cannot
  /// build the runtime's kernels), loads on the CPU. A GPU load that does
  /// not answer is left to the load timeout.
  static Future<InferenceModel> _loadGpuThenCpu(
      LlmModelLoader loader, String path) async {
    try {
      return await loader(path, PreferredBackend.gpu);
    } catch (e) {
      debugPrint('GemmaClassifier: GPU load failed, loading on CPU: $e');
      return loader(path, PreferredBackend.cpu);
    }
  }

  Future<InferenceModel> _loadIntoRuntime(
      String path, PreferredBackend backend) async {
    if (!_pluginInitialized) {
      await FlutterGemma.initialize();
      _pluginInitialized = true;
    }
    await FlutterGemma.installModel(
      modelType: _spec.modelType,
      fileType: _spec.fileType,
    ).fromFile(path).install();
    return FlutterGemmaPlugin.instance.createModel(
      modelType: _spec.modelType,
      fileType: _spec.fileType,
      maxTokens: _spec.maxTokens,
      preferredBackend: backend,
    );
  }

  /// Release the loaded model and its device memory, undoing [warmUp].
  ///
  /// Releasing the model after capture avoids retaining its GPU allocation
  /// while the app is idle.
  ///
  /// Safe to call when nothing was ever loaded, when a boot failed, and twice
  /// in a row — [_modelFuture] is cleared FIRST, so a concurrent [warmUp]
  /// starts a fresh boot rather than adopting the instance being closed.
  ///
  /// Cost of the next [warmUp]: a full cold load (S1 measured 9.7 s, plus the
  /// 2.4 GiB weight upload to the GPU). That is paid inside `start()`, which
  /// already awaits `warmUp()` — so this trades no new latency surface for the
  /// memory, it just stops the app from hoarding it while idle.
  Future<void> release() async {
    final pending = _modelFuture;
    _modelFuture = null;
    if (pending == null) return;
    try {
      final model = await pending;
      await model.close();
    } catch (e, s) {
      // A failed boot or a close that throws must never break capture
      // teardown — same "never crash the loop" convention as the engine.
      debugPrint('GemmaClassifier: model release failed: $e\n$s');
    }
  }

  /// Run the classifier prompt against the LLM and return the raw
  /// response text. Caller is responsible for parsing the verdict token.
  Future<String> classifyRaw(String transcript) async {
    final prompt = classifierPrompt(transcript);
    final inject = _injectedCall;
    if (inject != null) {
      return inject(prompt);
    }
    final pending = _modelFuture;
    if (pending == null) {
      // [release] clears [_modelFuture], and [warmUp] is what sets it, so a
      // null here is always an ordering mistake by the caller. Say which one
      // it is: the bare `!` turned it into a null check failure with no hint
      // that warmUp/release were involved.
      //
      // Defensive diagnostics, not a live bug being closed. An inference
      // already past this line holds its own model reference and is unaffected
      // by a concurrent release, and `DetectionEngine` runs no cycle once
      // stopped, so no production path is known to reach here. This exists so
      // that if one ever does, the log names the ordering instead of a null.
      throw StateError(
        'GemmaClassifier: classifyRaw before warmUp / after release',
      );
    }
    final model = await pending;
    final session = await model.createSession();
    try {
      await session.addQueryChunk(Message.text(text: prompt));
      return await session.getResponse();
    } finally {
      await session.close();
    }
  }
}
