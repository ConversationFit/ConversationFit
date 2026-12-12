import 'dart:async';
import 'dart:io';

import 'package:conversationfit/features/comprehension/llm_model_config.dart';
import 'package:conversationfit/features/comprehension/llm_model_store.dart';
import 'package:flutter_gemma/core/model.dart';
import 'package:flutter_test/flutter_test.dart';

/// The text model download streams to a temp file,
/// reports progress, and fails on a stall rather than on total time.
void main() {
  late Directory dir;

  setUp(() => dir = Directory.systemTemp.createTempSync('llm_store_test_'));
  tearDown(() => dir.deleteSync(recursive: true));

  LlmModelSpec specFor(Uri uri) => LlmModelSpec(
        modelType: ModelType.gemma4,
        fileType: ModelFileType.litertlm,
        fileName: 'model.litertlm',
        downloadUri: uri,
      );

  test('a download reports from zero and lands under the model name',
      () async {
    final progress = <(int, int?)>[];
    final store = LlmModelStore(
      supportDirResolver: () async => dir,
      downloadToFile: (url, target, onProgress) async {
        await target.writeAsBytes(const [1, 2, 3, 4]);
        onProgress(4, 4);
      },
    );
    final path = await store.ensureStaged(
        specFor(Uri.parse('https://example.invalid/m')),
        onDownload: (r, t) => progress.add((r, t)));

    expect(File(path).readAsBytesSync(), [1, 2, 3, 4]);
    expect(progress, [(0, null), (4, 4)]);
    expect(dir.listSync().whereType<File>().map((f) => f.path),
        [path]);
  });

  test('a staged file is used without a download', () async {
    File('${dir.path}/model.litertlm').writeAsBytesSync(const [0]);
    var reported = false;
    final store = LlmModelStore(
      supportDirResolver: () async => dir,
      downloadToFile: (url, target, onProgress) async =>
          throw 'must not download',
    );
    await store.ensureStaged(specFor(Uri.parse('https://example.invalid/m')),
        onDownload: (_, __) => reported = true);
    expect(reported, isFalse);
  });

  test('a failed download leaves no file a later start would trust',
      () async {
    final store = LlmModelStore(
      supportDirResolver: () async => dir,
      downloadToFile: (url, target, onProgress) async {
        await target.writeAsBytes(const [1, 2]);
        throw const HttpException('Connection closed');
      },
    );
    await expectLater(
        store.ensureStaged(specFor(Uri.parse('https://example.invalid/m'))),
        throwsA(isA<MissingLlmModelException>()));
    expect(dir.listSync(), isEmpty);
  });

  group('default download', () {
    late HttpServer server;
    late Completer<void> release;
    final body = List<int>.generate(8, (i) => i + 1);
    var requests = <String?>[];

    setUp(() async {
      release = Completer<void>();
      requests = [];
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        final range = request.headers.value(HttpHeaders.rangeHeader);
        requests.add(range);
        // Unbuffered, or a flush of a few bytes never reaches the client
        // before the body ends and every case reads as one late chunk.
        final response = request.response..bufferOutput = false;
        switch (request.uri.path) {
          case '/stall':
            // Half the file, then nothing; a resume gets nothing at all.
            if (range != null) {
              await release.future;
              return;
            }
            response.contentLength = 8;
            response.add(body.sublist(0, 4));
            await response.flush();
            await release.future;
          case '/steady':
            // One byte a second for longer than the idle bound in total.
            response.contentLength = 8;
            for (final b in body) {
              response.add([b]);
              await response.flush();
              await Future<void>.delayed(const Duration(milliseconds: 400));
            }
            await response.close();
          case '/drop':
            // First connection ends after half the file; a range request
            // gets the rest.
            if (range == null) {
              response.contentLength = 8;
              final socket = await response.detachSocket();
              socket.add(body.sublist(0, 4));
              await socket.flush();
              socket.destroy();
            } else {
              final from = int.parse(range.substring(6, range.length - 1));
              response
                ..statusCode = 206
                ..contentLength = 8 - from
                ..headers.set(HttpHeaders.contentRangeHeader,
                    'bytes $from-7/8')
                ..add(body.sublist(from));
              await response.close();
            }
          case '/shifted':
            // The first connection drops after half the file; the range
            // answer starts at another byte, so the client starts over and
            // gets the whole file.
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
          default:
            response.contentLength = 8;
            response.add(body.sublist(0, 4));
            await response.flush();
            await Future<void>.delayed(const Duration(milliseconds: 100));
            response.add(body.sublist(4));
            await response.close();
        }
      });
    });

    tearDown(() async {
      if (!release.isCompleted) release.complete();
      await server.close(force: true);
    });

    Uri at(String path) => Uri.parse('http://127.0.0.1:${server.port}$path');

    test('a live download completes with its progress', () async {
      final progress = <(int, int?)>[];
      final store = LlmModelStore(
        supportDirResolver: () async => dir,
        idleTimeout: const Duration(seconds: 5),
      );
      final path = await store.ensureStaged(specFor(at('/ok')),
          onDownload: (r, t) => progress.add((r, t)));
      expect(File(path).readAsBytesSync(), body);
      expect(progress.first, (0, null));
      expect(progress.last, (8, 8));
    });

    test('a slow but steady download outlasting the idle bound completes',
        () async {
      final store = LlmModelStore(
        supportDirResolver: () async => dir,
        idleTimeout: const Duration(seconds: 1),
      );
      final watch = Stopwatch()..start();
      final path = await store.ensureStaged(specFor(at('/steady')));
      expect(watch.elapsed, greaterThan(const Duration(seconds: 2)));
      expect(File(path).readAsBytesSync(), body);
      expect(requests, [null]);
    });

    test('a dropped connection resumes from the received bytes', () async {
      final store = LlmModelStore(
        supportDirResolver: () async => dir,
        idleTimeout: const Duration(seconds: 5),
      );
      final path = await store.ensureStaged(specFor(at('/drop')));
      expect(File(path).readAsBytesSync(), body);
      expect(requests, [null, 'bytes=4-']);
    });

    test('a resume answered from another byte starts over', () async {
      final store = LlmModelStore(
        supportDirResolver: () async => dir,
        idleTimeout: const Duration(seconds: 5),
      );
      final path = await store.ensureStaged(specFor(at('/shifted')));
      expect(File(path).readAsBytesSync(), body);
      expect(requests, [null, 'bytes=4-', null]);
    });

    test('a stalled download fails once a retry receives nothing', () async {
      final store = LlmModelStore(
        supportDirResolver: () async => dir,
        idleTimeout: const Duration(milliseconds: 300),
      );
      await expectLater(
        store
            .ensureStaged(specFor(at('/stall')))
            .timeout(const Duration(seconds: 10)),
        throwsA(isA<MissingLlmModelException>()),
      );
      expect(dir.listSync(), isEmpty);
    });
  });
}
