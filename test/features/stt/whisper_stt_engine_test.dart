import 'dart:async';
import 'dart:io';

import 'package:conversationfit/features/audio_capture/audio_buffer.dart';
import 'package:conversationfit/features/stt/stt_config.dart';
import 'package:conversationfit/features/stt/stt_engine.dart';
import 'package:conversationfit/features/stt/stt_inbox.dart';
import 'package:conversationfit/features/stt/stt_model_store.dart';
import 'package:conversationfit/features/stt/stt_serial.dart';
import 'package:conversationfit/features/stt/whisper_stt_engine.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  whisperThreadsTests();
  group('WhisperSttEngine', () {
    late Directory tmpDir;
    late SttModelStore store;
    late SttInbox inbox;
    // One fresh chain per test, shared by the inbox and every engine the
    // test builds, so the engine's finally-cleanup re-enters the same chain
    // (reentrancy) and a fresh instance avoids the shared-chain FakeAsync
    // wedge (see SttSerialChain doc).
    late SttSerialChain chain;

    setUp(() async {
      tmpDir = await Directory.systemTemp.createTemp('whisper_engine_test_');
      // Pre-create a fake "staged" model file, already marked active for
      // defaultSttModel's quantization, so ensureStaged short-circuits
      // without touching the network or assets (see stt_model_store's
      // variant-marker no-op path).
      final modelDir = Directory('${tmpDir.path}/models');
      await modelDir.create();
      // Derive the slot name from defaultSttModel so this stays correct if the
      // default model changes (e.g. tiny -> small).
      await File('${modelDir.path}/${defaultSttModel.whisperGgmlFileName}')
          .writeAsBytes(const [0, 0, 0]);
      await File('${modelDir.path}/${defaultSttModel.whisperGgmlFileName}.variant')
          .writeAsString(defaultSttModel.quantization.fileSuffix);

      store = SttModelStore(
        modelDirResolver: () async => modelDir.path,
        downloadBytes: (url) async => throw 'must not download',
        loadAsset: (p) async => throw 'must not consult assets',
      );
      chain = SttSerialChain();
      inbox = SttInbox(cacheDirResolver: () async => tmpDir, chain: chain);
    });

    tearDown(() async {
      if (await tmpDir.exists()) {
        await tmpDir.delete(recursive: true);
      }
    });

    test('warmUp idempotent (repeat calls do not re-stage)', () async {
      final engine = WhisperSttEngine(
        spec: defaultSttModel,
        store: store,
        inbox: inbox,
        chain: chain,
        transcribe: ({required model, required audioPath, required language})
            async => 'unused',
      );
      await engine.warmUp();
      await engine.warmUp();
    });

    test('transcribe returns transcript+latency and clears the inbox',
        () async {
      String? capturedPath;
      String? capturedLang;
      final engine = WhisperSttEngine(
        spec: defaultSttModel,
        store: store,
        inbox: inbox,
        chain: chain,
        transcribe: (
            {required model, required audioPath, required language}) async {
          capturedPath = audioPath;
          capturedLang = language;
          // Verify the engine actually staged the WAV.
          expect(await File(audioPath).exists(), true);
          return ' Hallo Welt ';
        },
      );
      final snippet = AudioSnippet(
        samples: List<int>.filled(16000, 0),
        sampleRateHz: 16000,
        capturedAt: DateTime.now(),
      );

      final result = await engine.transcribe(snippet);
      expect(result.transcript, 'Hallo Welt',
          reason: 'leading/trailing whitespace from whisper.cpp trimmed');
      expect(result.latencyMs, greaterThanOrEqualTo(0));
      expect(capturedLang, 'auto',
          reason: 'default is whisper.cpp\'s auto-detect token — the '
              'engine no longer pins German');
      expect(capturedPath, endsWith('/$sttInboxDirName/audio.wav'));
      expect(await inbox.isEmpty(), true,
          reason: 'inbox must be cleared after a successful call');
    });

    test('null return surfaces as StateError and inbox still cleared',
        () async {
      final engine = WhisperSttEngine(
        spec: defaultSttModel,
        store: store,
        inbox: inbox,
        chain: chain,
        transcribe: ({required model, required audioPath, required language})
            async => null,
      );
      final snippet = AudioSnippet(
        samples: const [],
        sampleRateHz: 16000,
        capturedAt: DateTime.now(),
      );
      await expectLater(
        engine.transcribe(snippet),
        throwsA(isA<StateError>()),
      );
      expect(await inbox.isEmpty(), true);
    });

    test('inbox is cleared even when the transcribe call throws', () async {
      final engine = WhisperSttEngine(
        spec: defaultSttModel,
        store: store,
        inbox: inbox,
        chain: chain,
        transcribe: ({required model, required audioPath, required language})
            async => throw StateError('whisper exploded'),
      );
      final snippet = AudioSnippet(
        samples: const [],
        sampleRateHz: 16000,
        capturedAt: DateTime.now(),
      );
      await expectLater(
        engine.transcribe(snippet),
        throwsA(isA<StateError>()),
      );
      expect(await inbox.isEmpty(), true);
    });

    test('transcribeWavFile returns ordered segments with values', () async {
      final engine = WhisperSttEngine(
        spec: defaultSttModel,
        store: store,
        inbox: inbox,
        chain: chain,
        segments: ({required model, required audioPath, required language, required threads})
            async {
          expect(language, 'auto',
              reason: 'default is whisper.cpp\'s auto-detect token — the '
                  'engine no longer pins German');
          return const [
            SttSegment(
              from: Duration(milliseconds: 0),
              to: Duration(milliseconds: 1500),
              text: 'Hallo',
            ),
            SttSegment(
              from: Duration(milliseconds: 1500),
              to: Duration(milliseconds: 3200),
              text: 'Welt',
            ),
          ];
        },
      );

      final segments = await engine.transcribeWavFile('${tmpDir.path}/x.wav');
      expect(segments.map((s) => s.text).toList(), ['Hallo', 'Welt']);
      expect(segments.first.from, Duration.zero);
      expect(segments.first.to, const Duration(milliseconds: 1500));
      expect(segments.last.from, const Duration(milliseconds: 1500));
      expect(segments.last.to, const Duration(milliseconds: 3200));
      // Segment path must not stage or clear the inbox — the WAV is
      // caller-managed.
      expect(await inbox.isEmpty(), true);
    });

    test('transcribeWavFile throws StateError when the call returns null',
        () async {
      final engine = WhisperSttEngine(
        spec: defaultSttModel,
        store: store,
        inbox: inbox,
        chain: chain,
        segments: ({required model, required audioPath, required language, required threads})
            async => null,
      );
      await expectLater(
        engine.transcribeWavFile('${tmpDir.path}/x.wav'),
        throwsA(isA<StateError>()),
      );
    });

    test('a file transcription queues behind an in-flight snippet call',
        () async {
      final firstCallStarted = Completer<void>();
      final releaseFirstCall = Completer<String?>();
      final order = <String>[];

      final engine = WhisperSttEngine(
        spec: defaultSttModel,
        store: store,
        inbox: inbox,
        chain: chain,
        transcribe: (
            {required model, required audioPath, required language}) async {
          order.add('snippet-start');
          firstCallStarted.complete();
          final text = await releaseFirstCall.future;
          order.add('snippet-end');
          return text;
        },
        segments: ({required model, required audioPath, required language, required threads})
            async {
          order.add('file-run');
          return const <SttSegment>[];
        },
      );

      final snippet = AudioSnippet(
        samples: List<int>.filled(16000, 0),
        sampleRateHz: 16000,
        capturedAt: DateTime.now(),
      );
      final snippetFuture = engine.transcribe(snippet);
      await firstCallStarted.future;

      // Kick off the file transcription while the snippet call is held open.
      final fileFuture = engine.transcribeWavFile('${tmpDir.path}/x.wav');

      // Give the event loop turns to (incorrectly) let the file call run.
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      expect(order, ['snippet-start'],
          reason: 'file call must not start until the snippet call finishes');

      releaseFirstCall.complete(' held ');
      await snippetFuture;
      await fileFuture;
      expect(order, ['snippet-start', 'snippet-end', 'file-run']);
    });

    test("transcribe's finally-cleanup runs inline and does not deadlock",
        () async {
      // The engine's clearAll runs from inside the chain (reentrancy). If it
      // queued on the chain instead of running inline this would hang.
      final engine = WhisperSttEngine(
        spec: defaultSttModel,
        store: store,
        inbox: inbox,
        chain: chain,
        transcribe: ({required model, required audioPath, required language})
            async => 'ok',
      );
      final snippet = AudioSnippet(
        samples: List<int>.filled(16000, 0),
        sampleRateHz: 16000,
        capturedAt: DateTime.now(),
      );
      final result =
          await engine.transcribe(snippet).timeout(const Duration(seconds: 5));
      expect(result.transcript, 'ok');
      expect(await inbox.isEmpty(), true);
    });

    test('an inbox sweep queues behind an in-flight transcription', () async {
      final firstCallStarted = Completer<void>();
      final releaseFirstCall = Completer<String?>();
      final order = <String>[];

      final engine = WhisperSttEngine(
        spec: defaultSttModel,
        store: store,
        inbox: inbox,
        chain: chain,
        transcribe: (
            {required model, required audioPath, required language}) async {
          order.add('transcribe-start');
          firstCallStarted.complete();
          final text = await releaseFirstCall.future;
          // The staged WAV is still on disk here — a racing sweep must not
          // have unlinked it.
          expect(await File(audioPath).exists(), true);
          order.add('transcribe-end');
          return text;
        },
      );

      final snippet = AudioSnippet(
        samples: List<int>.filled(16000, 0),
        sampleRateHz: 16000,
        capturedAt: DateTime.now(),
      );
      final transcribeFuture = engine.transcribe(snippet);
      await firstCallStarted.future;

      // External sweep on the same chain while the transcription is held.
      final sweepFuture = inbox.clearAll();
      order.add('sweep-requested');

      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      expect(order, ['transcribe-start', 'sweep-requested'],
          reason: 'the external sweep must wait for the transcription');

      releaseFirstCall.complete(' done ');
      await transcribeFuture;
      await sweepFuture;
      expect(order,
          ['transcribe-start', 'sweep-requested', 'transcribe-end']);
      expect(await inbox.isEmpty(), true);
    });
  });
}

void whisperThreadsTests() {
  test('the request sends at most 4 threads, never the plugin default 6', () {
    final request = buildTranscribeRequest('/a.wav', 'auto');
    expect(request.threads, whisperThreads);
    expect(request.threads, lessThanOrEqualTo(4));
    expect(request.threads, greaterThan(0));
    expect(request.language, 'auto');
  });
}
