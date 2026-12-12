import 'dart:io';

import 'package:conversationfit/features/stt/stt_config.dart';
import 'package:conversationfit/features/stt/stt_model_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:whisper_ggml/whisper_ggml.dart';

void main() {
  late Directory tmpDir;

  setUp(() async {
    tmpDir = await Directory.systemTemp.createTemp('stt_model_store_test_');
  });

  tearDown(() async {
    if (await tmpDir.exists()) {
      await tmpDir.delete(recursive: true);
    }
  });

  group('SttModelStore.ensureStaged', () {
    test(
        'legacy slot without a marker is treated as unknown and overwritten',
        () async {
      // Simulates a legacy install: the fixed slot has a file but no
      // `.variant` marker, because marker tracking didn't exist yet.
      // The store must not trust it as-is — it overwrites
      // from the requested variant's staged file and writes the marker.
      const spec = SttModelSpec(
        model: WhisperModel.tiny,
        quantization: SttQuantization.q5_1,
      );
      final legacySlot = File('${tmpDir.path}/${spec.whisperGgmlFileName}');
      await legacySlot.writeAsBytes(const [1, 2, 3]);

      var downloads = 0;
      final store = SttModelStore(
        modelDirResolver: () async => tmpDir.path,
        downloadBytes: (url) async {
          downloads++;
          return const [9, 9, 9];
        },
        loadAsset: (path) async => throw 'assets must not be consulted',
      );

      final path = await store.ensureStaged(spec);
      expect(path, legacySlot.path);
      expect(downloads, 1);
      expect(await legacySlot.readAsBytes(), [9, 9, 9]);
      final marker = File('${legacySlot.path}.variant');
      expect(await marker.exists(), true);
      expect(await marker.readAsString(), 'q5_1');
    });

    test(
        'selecting a variant on an empty model dir stages it, activates '
        'the slot, and writes the marker', () async {
      const spec = SttModelSpec(
        model: WhisperModel.tiny,
        quantization: SttQuantization.q8_0,
      );
      final store = SttModelStore(
        modelDirResolver: () async => tmpDir.path,
        downloadBytes: (url) async => const [0xAA],
        loadAsset: (path) async => throw 'assets must not be consulted',
      );

      final path = await store.ensureStaged(spec);
      expect(path, '${tmpDir.path}/ggml-tiny.bin');
      expect(await File('${tmpDir.path}/ggml-tiny-q8_0.bin').exists(), false,
          reason: 'activation moves the staged file, one copy on disk');
      expect(await File(path).readAsBytes(), [0xAA]);
      expect(
          await File('${tmpDir.path}/ggml-tiny.bin.variant').readAsString(),
          'q8_0');
    });

    test(
        'switching variants moves the staged file into the slot and '
        'downloads the other variant again on the way back', () async {
      const q5Spec = SttModelSpec(
        model: WhisperModel.tiny,
        quantization: SttQuantization.q5_1,
      );
      const q8Spec = SttModelSpec(
        model: WhisperModel.tiny,
        quantization: SttQuantization.q8_0,
      );
      // q5_1 active in the slot, q8_0 staged.
      await File('${tmpDir.path}/ggml-tiny-q8_0.bin').writeAsBytes(const [8]);
      await File('${tmpDir.path}/ggml-tiny.bin').writeAsBytes(const [5]);
      await File('${tmpDir.path}/ggml-tiny.bin.variant').writeAsString('q5_1');

      var downloads = 0;
      final store = SttModelStore(
        modelDirResolver: () async => tmpDir.path,
        downloadBytes: (url) async {
          downloads++;
          return const [5];
        },
        loadAsset: (path) async => throw 'assets must not be consulted',
      );

      final path = await store.ensureStaged(q8Spec);
      expect(downloads, 0, reason: 'q8_0 was already staged on disk');
      expect(await File(path).readAsBytes(), [8]);
      expect(await File('${tmpDir.path}/ggml-tiny-q8_0.bin').exists(), false);
      expect(
          await File('${tmpDir.path}/ggml-tiny.bin.variant').readAsString(),
          'q8_0');

      // The q5_1 occupant was replaced, so going back downloads it again.
      expect(await store.isStaged(q5Spec), false);
      final backPath = await store.ensureStaged(q5Spec);
      expect(downloads, 1);
      expect(await File(backPath).readAsBytes(), [5]);
      expect(
          await File('${tmpDir.path}/ggml-tiny.bin.variant').readAsString(),
          'q5_1');
    });

    test('a slot holding the variant per marker counts as staged', () async {
      const spec = SttModelSpec(
        model: WhisperModel.tiny,
        quantization: SttQuantization.q5_1,
      );
      final store = SttModelStore(modelDirResolver: () async => tmpDir.path);
      await File('${tmpDir.path}/ggml-tiny.bin').writeAsBytes(const [5]);
      expect(await store.isStaged(spec), false, reason: 'no marker');
      await File('${tmpDir.path}/ggml-tiny.bin.variant').writeAsString('q5_1');
      expect(await store.isStaged(spec), true);
    });

    test('housekeeping drops a staged duplicate of the slot variant',
        () async {
      const spec = SttModelSpec(
        model: WhisperModel.tiny,
        quantization: SttQuantization.q5_1,
      );
      final staged = File('${tmpDir.path}/ggml-tiny-q5_1.bin')
        ..writeAsBytesSync(const [5]);
      final other = File('${tmpDir.path}/ggml-tiny-q8_0.bin')
        ..writeAsBytesSync(const [8]);
      File('${tmpDir.path}/ggml-tiny.bin').writeAsBytesSync(const [5]);
      File('${tmpDir.path}/ggml-tiny.bin.variant').writeAsStringSync('q5_1');

      final store = SttModelStore(modelDirResolver: () async => tmpDir.path);
      expect(await store.isStaged(spec), true);
      expect(staged.existsSync(), false);
      expect(other.existsSync(), true,
          reason: 'a different variant is not a duplicate');
      expect(File('${tmpDir.path}/ggml-tiny.bin').existsSync(), true);
    });

    test('housekeeping deletes only orphaned model files, once', () async {
      const spec = SttModelSpec(
        model: WhisperModel.tiny,
        quantization: SttQuantization.q5_1,
      );
      final orphans = [
        'ggml-turbo-de.bin',
        'ggml-turbo-de.bin.variant',
        'ggml-turbo-de.bin.123.4.part',
        'ggml-turbo-de-q5_0.bin',
        'ggml-old-model.bin.part',
      ].map((n) => File('${tmpDir.path}/$n')..writeAsBytesSync(const [1]))
          .toList();
      final kept = [
        'ggml-tiny.bin',
        'ggml-tiny.en.bin',
        'ggml-large-v3-turbo-q5_0.bin',
        'ggml-large-v3-turbo-q5_0.bin.77.1.part',
        'notes.txt',
        'ggml-readme.txt',
        'other.bin',
      ].map((n) => File('${tmpDir.path}/$n')..writeAsBytesSync(const [2]))
          .toList();
      Directory('${tmpDir.path}/ggml-dir.bin').createSync();

      final store = SttModelStore(modelDirResolver: () async => tmpDir.path);
      await store.isStaged(spec);
      for (final f in orphans) {
        expect(f.existsSync(), false, reason: f.path);
      }
      for (final f in kept) {
        expect(f.existsSync(), true, reason: f.path);
      }
      expect(Directory('${tmpDir.path}/ggml-dir.bin').existsSync(), true);

      // Runs once: a file appearing later is left alone.
      final late = File('${tmpDir.path}/ggml-turbo-de.bin')
        ..writeAsBytesSync(const [3]);
      await store.isStaged(spec);
      expect(late.existsSync(), true);
    });

    test('re-selecting the already-active variant is a full no-op',
        () async {
      const spec = SttModelSpec(
        model: WhisperModel.tiny,
        quantization: SttQuantization.q5_1,
      );
      await File('${tmpDir.path}/ggml-tiny.bin').writeAsBytes(const [5]);
      await File('${tmpDir.path}/ggml-tiny.bin.variant').writeAsString('q5_1');

      var downloads = 0;
      var assetLoads = 0;
      final store = SttModelStore(
        modelDirResolver: () async => tmpDir.path,
        downloadBytes: (url) async {
          downloads++;
          return const [];
        },
        loadAsset: (path) async {
          assetLoads++;
          return const [];
        },
      );

      final path = await store.ensureStaged(spec);
      expect(path, '${tmpDir.path}/ggml-tiny.bin');
      expect(downloads, 0);
      expect(assetLoads, 0);
      expect(await File(path).readAsBytes(), [5],
          reason: 'slot must be untouched, not re-copied over itself');
    });

    test('publicDownload stages from HuggingFace and writes to disk',
        () async {
      const spec = SttModelSpec(
        model: WhisperModel.tiny,
        quantization: SttQuantization.q5_1,
        source: SttModelSource.publicDownload,
      );
      Uri? capturedUrl;
      final store = SttModelStore(
        modelDirResolver: () async => tmpDir.path,
        downloadBytes: (url) async {
          capturedUrl = url;
          return [0xAA, 0xBB, 0xCC];
        },
        loadAsset: (path) async => throw 'assets must not be consulted',
      );

      final path = await store.ensureStaged(spec);
      expect(path, '${tmpDir.path}/ggml-tiny.bin');
      expect(await File(path).readAsBytes(), [0xAA, 0xBB, 0xCC]);
      expect(capturedUrl.toString(),
          'https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-tiny-q5_1.bin');
    });

    test('publicDownload failure throws MissingSttModelException',
        () async {
      const spec = SttModelSpec(
        model: WhisperModel.tiny,
        quantization: SttQuantization.q5_1,
        source: SttModelSource.publicDownload,
      );
      final store = SttModelStore(
        modelDirResolver: () async => tmpDir.path,
        downloadBytes: (url) async => throw 'network down',
        loadAsset: (path) async => throw 'assets must not be consulted',
      );

      expect(
        () => store.ensureStaged(spec),
        throwsA(isA<MissingSttModelException>()),
      );
    });

    test('bundledOnly stages from assets/models/ and writes to disk',
        () async {
      const spec = SttModelSpec(
        model: WhisperModel.tiny,
        quantization: SttQuantization.q5_1,
        source: SttModelSource.bundledOnly,
      );
      String? capturedAsset;
      final store = SttModelStore(
        modelDirResolver: () async => tmpDir.path,
        downloadBytes: (url) async => throw 'network must not be consulted',
        loadAsset: (assetPath) async {
          capturedAsset = assetPath;
          return [0x11, 0x22];
        },
      );

      final path = await store.ensureStaged(spec);
      expect(path, '${tmpDir.path}/ggml-tiny.bin');
      expect(await File(path).readAsBytes(), [0x11, 0x22]);
      expect(capturedAsset, 'assets/models/ggml-tiny-q5_1.bin');
    });

    test('bundledOnly missing asset throws MissingSttModelException',
        () async {
      const spec = SttModelSpec(
        model: WhisperModel.tiny,
        quantization: SttQuantization.q5_1,
        source: SttModelSource.bundledOnly,
      );
      final store = SttModelStore(
        modelDirResolver: () async => tmpDir.path,
        downloadBytes: (url) async => throw 'network must not be consulted',
        loadAsset: (path) async => throw 'no such asset',
      );

      expect(
        () => store.ensureStaged(spec),
        throwsA(isA<MissingSttModelException>()),
      );
    });

    test('error message names the spec file and the tried source', () async {
      const spec = SttModelSpec(
        model: WhisperModel.tiny,
        quantization: SttQuantization.q5_1,
        source: SttModelSource.publicDownload,
      );
      final store = SttModelStore(
        modelDirResolver: () async => tmpDir.path,
        downloadBytes: (url) async => throw 'timeout',
        loadAsset: (p) async => throw 'unused',
      );
      try {
        await store.ensureStaged(spec);
        fail('should throw');
      } on MissingSttModelException catch (e) {
        final msg = e.toString();
        expect(msg, contains('ggml-tiny-q5_1.bin'));
        expect(msg, contains('HuggingFace'));
        expect(msg, contains('timeout'));
      }
    });

    test(
        'unstageable variant throws naming the requested variant, even '
        'when a different variant is already active in the slot',
        () async {
      // An unrelated variant (q5_1) is already staged and active; q8_0
      // is requested but cannot be staged from either seam.
      await File('${tmpDir.path}/ggml-tiny-q5_1.bin').writeAsBytes(const [5]);
      await File('${tmpDir.path}/ggml-tiny.bin').writeAsBytes(const [5]);
      await File('${tmpDir.path}/ggml-tiny.bin.variant').writeAsString('q5_1');

      const spec = SttModelSpec(
        model: WhisperModel.tiny,
        quantization: SttQuantization.q8_0,
        source: SttModelSource.publicDownload,
      );
      final store = SttModelStore(
        modelDirResolver: () async => tmpDir.path,
        downloadBytes: (url) async => throw 'network down',
        loadAsset: (p) async => throw 'unused',
      );

      try {
        await store.ensureStaged(spec);
        fail('should throw');
      } on MissingSttModelException catch (e) {
        expect(e.toString(), contains('ggml-tiny-q8_0.bin'));
      }
      // The slot must be left as-is on a failed activation.
      expect(await File('${tmpDir.path}/ggml-tiny.bin').readAsBytes(), [5]);
      expect(
          await File('${tmpDir.path}/ggml-tiny.bin.variant').readAsString(),
          'q5_1');
    });

    test('fp16 stages under its own file name and downloads from the '
        'correctly-suffixed HuggingFace URI', () async {
      const spec = SttModelSpec(
        model: WhisperModel.tiny,
        quantization: SttQuantization.fp16,
      );
      expect(spec.stagedFileName, 'ggml-tiny-fp16.bin');
      // Upstream ships medium as q5_0 only (ggml-medium-q5_1.bin is a 404),
      // so the global q5_1 setting resolves down for that one size rather
      // than building a URL that does not exist.
      const mediumSpec = SttModelSpec(
        model: WhisperModel.medium,
        quantization: SttQuantization.q5_1,
      );
      expect(mediumSpec.effectiveQuantization, SttQuantization.q5_0);
      expect(mediumSpec.stagedFileName, 'ggml-medium-q5_0.bin');
      expect(mediumSpec.whisperGgmlFileName, 'ggml-medium.bin');
      // Other sizes are untouched by that substitution.
      const smallSpec = SttModelSpec(
        model: WhisperModel.small,
        quantization: SttQuantization.q5_1,
      );
      expect(smallSpec.stagedFileName, 'ggml-small-q5_1.bin');
      expect(
        spec.huggingFaceUri.toString(),
        'https://huggingface.co/ggerganov/whisper.cpp/resolve/main/'
        'ggml-tiny-fp16.bin',
      );

      Uri? capturedUrl;
      final store = SttModelStore(
        modelDirResolver: () async => tmpDir.path,
        downloadBytes: (url) async {
          capturedUrl = url;
          return const [0xFF];
        },
        loadAsset: (path) async => throw 'assets must not be consulted',
      );

      final path = await store.ensureStaged(spec);
      expect(capturedUrl, spec.huggingFaceUri);
      expect(await File(path).readAsBytes(), [0xFF]);
    });
  });

  // Buffering a model download in one growable List<int> can exhaust memory.
  // Production streams to a file; these tests pin the staging contract.
  group('SttModelStore download staging', () {
    late Directory tmpDir;
    setUp(() async {
      tmpDir = await Directory.systemTemp.createTemp('stt-store-dl');
    });
    tearDown(() async {
      if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
    });

    test('streams the model to the staged path via the file seam', () async {
      const spec = SttModelSpec(
        model: WhisperModel.medium,
        quantization: SttQuantization.q5_1,
      );
      Uri? asked;
      final store = SttModelStore(
        modelDirResolver: () async => tmpDir.path,
        downloadToFile: (url, target, _) async {
          asked = url;
          await target.writeAsBytes(const [4, 2]);
        },
        loadAsset: (path) async => throw 'assets must not be consulted',
      );

      await store.ensureStaged(spec);
      expect(asked.toString(), endsWith('ggml-medium-q5_0.bin'),
          reason: 'medium is published as q5_0 only');
      expect(File('${tmpDir.path}/ggml-medium-q5_0.bin').existsSync(), false,
          reason: 'moved into the slot');
      expect(await File('${tmpDir.path}/ggml-medium.bin').readAsBytes(),
          [4, 2]);
    });

    test('Turbo: q5_0 only, standard URL, size checked', () async {
      const spec = SttModelSpec(
        model: WhisperModel.turbo,
        quantization: SttQuantization.fp16,
      );
      expect(spec.effectiveQuantization, SttQuantization.q5_0);
      expect(spec.stagedFileName, 'ggml-large-v3-turbo-q5_0.bin');
      expect(spec.whisperGgmlFileName, 'ggml-large-v3-turbo.bin');
      expect(spec.huggingFaceUri.toString(),
          'https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q5_0.bin');
      expect(spec.expectedBytes, 574041195);
      // A download of the wrong size is refused and leaves nothing staged.
      final store = SttModelStore(
        modelDirResolver: () async => tmpDir.path,
        downloadToFile: (url, target, _) async =>
            target.writeAsBytes(const [1, 2, 3]),
        loadAsset: (path) async => throw 'assets must not be consulted',
      );
      await expectLater(
          store.ensureStaged(spec), throwsA(isA<MissingSttModelException>()));
      expect(await File('${tmpDir.path}/ggml-large-v3-turbo-q5_0.bin').exists(),
          false);
    });

    test('isStaged is false until the model file is on disk', () async {
      const spec = SttModelSpec(
        model: WhisperModel.turbo,
        quantization: SttQuantization.q5_0,
      );
      final store = SttModelStore(modelDirResolver: () async => tmpDir.path);
      expect(await store.isStaged(spec), false);
      await File('${tmpDir.path}/${spec.stagedFileName}')
          .writeAsBytes(const [1]);
      expect(await store.isStaged(spec), true);
    });

    test('a failed download leaves no staged file and no .part behind',
        () async {
      const spec = SttModelSpec(
        model: WhisperModel.small,
        quantization: SttQuantization.q5_1,
      );
      final store = SttModelStore(
        modelDirResolver: () async => tmpDir.path,
        downloadToFile: (url, target, _) async {
          // Half a model arrives, then the connection dies.
          await target.writeAsBytes(const [1, 2, 3]);
          throw const SocketException('connection reset');
        },
        loadAsset: (path) async => throw 'assets must not be consulted',
      );

      await expectLater(
        store.ensureStaged(spec),
        throwsA(isA<MissingSttModelException>()),
      );
      expect(await File('${tmpDir.path}/ggml-small-q5_1.bin').exists(), false,
          reason: 'a truncated stump must never look like a staged model');
      expect(await File('${tmpDir.path}/ggml-small-q5_1.bin.part').exists(),
          false);
    });

    // Two SttModelStore instances exist over the same directory in
    // production (lib/detection_engine.dart,
    // lib/features/nuis/nui_transcription_service.dart) and can race to
    // stage the same spec. A shared, deterministic `.part` path let one
    // attempt's pre-download cleanup delete the file the other was still
    // writing; the survivor's rename could then promote a half-written
    // file into the trusted staged path forever.
    test(
        'two concurrent ensureStaged calls for the same spec stage into '
        'distinct temp files, and the staged file is exactly one complete '
        'download, never a half-written promotion', () async {
      const spec = SttModelSpec(
        model: WhisperModel.tiny,
        quantization: SttQuantization.q5_1,
      );

      final capturedTargets = <String>[];
      final starts = <DateTime>[];
      final ends = <DateTime>[];

      final store = SttModelStore(
        modelDirResolver: () async => tmpDir.path,
        downloadToFile: (url, target, _) async {
          // Each byte value distinguishes which attempt wrote it, so the
          // final staged content proves whether it is one clean download
          // or an interleaved mix of both.
          final byte = capturedTargets.isEmpty ? 0xAA : 0xBB;
          capturedTargets.add(target.path);
          starts.add(DateTime.now());
          // Hold the "download" open so both attempts are genuinely in
          // flight together, exercising the re-check-before-rename path
          // for whichever attempt finishes second.
          await Future<void>.delayed(const Duration(milliseconds: 30));
          await target.writeAsBytes(List.filled(100, byte), flush: true);
          ends.add(DateTime.now());
        },
        loadAsset: (path) async => throw 'assets must not be consulted',
      );

      final results = await Future.wait([
        store.ensureStaged(spec),
        store.ensureStaged(spec),
      ]);

      expect(capturedTargets.length, 2);
      expect(capturedTargets.toSet().length, 2,
          reason: 'each concurrent staging attempt must use its own temp '
              'file, never a shared deterministic path');
      expect(starts[1].isBefore(ends[0]), isTrue,
          reason: 'both downloads must genuinely overlap for this to '
              'exercise the concurrent-finish path');

      expect(results[0], results[1]);
      expect(File('${tmpDir.path}/ggml-tiny-q5_1.bin').existsSync(), false);
      final slot = File('${tmpDir.path}/ggml-tiny.bin');
      expect(await slot.exists(), true);
      final bytes = await slot.readAsBytes();
      expect(bytes.length, 100);
      expect(bytes.toSet().length, 1,
          reason: 'staged file must be exactly one complete download, not '
              'an interleaved mix of both attempts');

      final leftovers = tmpDir
          .listSync()
          .whereType<File>()
          .where((f) => f.path.contains('.part'))
          .toList();
      expect(leftovers, isEmpty,
          reason: 'the loser deletes its own redundant temp once it sees '
              'the winner already promoted');
    });

    test(
        'staging sweeps dead temps (foreign pid, legacy fixed .part) and '
        'leaves same-pid temps alone', () async {
      const spec = SttModelSpec(
        model: WhisperModel.tiny,
        quantization: SttQuantization.q5_1,
      );
      final stagedPath = '${tmpDir.path}/ggml-tiny-q5_1.bin';
      // A killed previous run (pid can never be ours again while we live)
      // and a pre-unique-temp build both strand temps forever without the
      // sweep; a same-pid temp may be a live peer and must survive.
      final deadForeign = File('$stagedPath.${pid + 1}.0.part')
        ..writeAsBytesSync([1, 2, 3]);
      final deadLegacy = File('$stagedPath.part')
        ..writeAsBytesSync([1, 2, 3]);
      final livePeer = File('$stagedPath.$pid.999.part')
        ..writeAsBytesSync([1, 2, 3]);

      final store = SttModelStore(
        modelDirResolver: () async => tmpDir.path,
        downloadToFile: (url, target, _) async {
          await target.writeAsBytes(List.filled(10, 0xAA), flush: true);
        },
        loadAsset: (path) async => throw 'assets must not be consulted',
      );
      await store.ensureStaged(spec);

      expect(deadForeign.existsSync(), false,
          reason: 'a temp from a dead process is swept before downloading');
      expect(deadLegacy.existsSync(), false,
          reason: 'the legacy fixed .part name is dead by construction');
      expect(livePeer.existsSync(), true,
          reason: 'a same-pid temp may belong to a live concurrent attempt '
              'and is never touched');
      expect(File('${tmpDir.path}/${spec.whisperGgmlFileName}').existsSync(),
          true);
    });
  });
  // A resume answered from another byte than the
  // ones on disk starts the file over instead of splicing it.
  test('a resume answered from another byte starts over', () async {
    final body = List<int>.generate(8, (i) => i + 1);
    final requests = <String?>[];
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      final range = request.headers.value(HttpHeaders.rangeHeader);
      requests.add(range);
      final response = request.response..bufferOutput = false;
      if (range != null) {
        response
          ..statusCode = 206
          ..contentLength = 6
          ..headers.set(HttpHeaders.contentRangeHeader, 'bytes 2-7/8')
          ..add(body.sublist(2));
        await response.close();
      } else if (requests.length == 1) {
        response.contentLength = 8;
        final socket = await response.detachSocket();
        socket.add(body.sublist(0, 4));
        await socket.flush();
        socket.destroy();
      } else {
        response.contentLength = 8;
        response.add(body);
        await response.close();
      }
    });
    final target = File('${tmpDir.path}/model.part');
    await SttModelStore.streamingDownload(const Duration(seconds: 5))(
        Uri.parse('http://127.0.0.1:${server.port}/m'), target, (_, __) {});
    expect(target.readAsBytesSync(), body);
    expect(requests, [null, 'bytes=4-', null]);
  });
}
