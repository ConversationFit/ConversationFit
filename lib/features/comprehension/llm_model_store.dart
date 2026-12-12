import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart' show rootBundle;
import 'package:path_provider/path_provider.dart';

import 'llm_model_config.dart';

/// Thrown when the configured LLM model file is not present on disk and
/// cannot be staged from the spec's source. Spec (Requirement
/// "Configurable model … fails loud if missing") parallels the STT
/// model store.
class MissingLlmModelException implements Exception {
  final String fileName;
  final String triedSource;

  const MissingLlmModelException({
    required this.fileName,
    required this.triedSource,
  });

  @override
  String toString() =>
      'MissingLlmModelException: LLM model "$fileName" not available. '
      'Tried: $triedSource. Pre-stage the file in the app support '
      'directory, or wire a permitted source before starting capture.';
}

/// Resolves an [LlmModelSpec] to a staged file path. Each
/// [LlmModelSource] has exactly one acquisition path; no cross-source
/// fallback.
class LlmModelStore {
  final Future<List<int>> Function(String assetPath) _loadAsset;
  final Future<Directory> Function() _supportDirResolver;

  /// Fetches the URL into [target]. A file sink, not bytes: the model is
  /// about 2.6 GB, and collecting it in memory first cannot finish on a
  /// phone (the same reason the STT store streams).
  final Future<void> Function(
      Uri url, File target, void Function(int received, int? total) onProgress)
      _downloadToFile;

  /// Longest wait for the next piece of a download (or for the server to
  /// answer) before it fails. A download that keeps receiving data runs as
  /// long as it needs, so a slow first download still completes; one that
  /// stalls fails start instead of holding it without end.
  static const Duration downloadIdleTimeout = Duration(seconds: 60);

  LlmModelStore({
    Future<List<int>> Function(String assetPath)? loadAsset,
    Future<Directory> Function()? supportDirResolver,
    Future<List<int>> Function(Uri url)? downloadBytes,
    Future<void> Function(Uri url, File target,
            void Function(int received, int? total) onProgress)?
        downloadToFile,
    Duration idleTimeout = downloadIdleTimeout,
  })  : _loadAsset = loadAsset ??
            ((String p) async => (await rootBundle.load(p))
                .buffer
                .asUint8List()
                .toList()),
        _supportDirResolver =
            supportDirResolver ?? getApplicationSupportDirectory,
        // The bytes seam stays for tests that inject a small payload.
        _downloadToFile = downloadToFile ??
            (downloadBytes != null
                ? ((Uri url, File target, _) async =>
                    target.writeAsBytes(await downloadBytes(url), flush: true))
                : _streamingDownload(idleTimeout));

  static Future<void> Function(
          Uri url, File target, void Function(int, int?) onProgress)
      _streamingDownload(Duration idle) =>
          (Uri url, File target, void Function(int, int?) onProgress) async {
    final client = HttpClient()..connectionTimeout = idle;
    final file = await target.open(mode: FileMode.write);
    var received = 0;
    int? total;
    try {
      // One attempt per connection. A connection that drops or stalls after
      // delivering data is resumed with a range request from the bytes on
      // disk, so a slow link whose server cuts long transfers still gets the
      // whole file; an attempt that receives nothing fails the download.
      while (true) {
        final before = received;
        try {
          final request = await client.getUrl(url);
          if (received > 0) {
            request.headers.set(HttpHeaders.rangeHeader, 'bytes=$received-');
          }
          final response = await request.close().timeout(idle);
          if (response.statusCode == 200) {
            // A full body: also what a server that ignores the range sends.
            if (received > 0) {
              await file.truncate(0);
              await file.setPosition(0);
              received = 0;
            }
            total = response.contentLength > 0 ? response.contentLength : null;
          } else if (response.statusCode == 206 && received > 0) {
            final range = response.headers.value(HttpHeaders.contentRangeHeader);
            if (range == null || !range.startsWith('bytes $received-')) {
              // Not the bytes after the ones on disk: those cannot be
              // continued, so the file starts again from its first byte.
              (await response.detachSocket()).destroy();
              await file.truncate(0);
              await file.setPosition(0);
              received = 0;
              continue;
            }
            final size = int.tryParse(range.split('/').last);
            total = size ??
                (response.contentLength > 0
                    ? received + response.contentLength
                    : total);
          } else {
            throw HttpException('HTTP ${response.statusCode}', uri: url);
          }
          onProgress(received, total);
          // Bounded per piece, not in total: a stalled connection ends this
          // attempt with a TimeoutException, a slow but live one keeps going.
          await for (final chunk in response.timeout(idle)) {
            await file.writeFrom(chunk);
            received += chunk.length;
            onProgress(received, total);
          }
          final expected = total;
          if (expected == null || received >= expected) return;
          throw HttpException('Connection closed at $received of $expected',
              uri: url);
        } on IOException {
          if (received == before) rethrow;
        } on TimeoutException {
          if (received == before) rethrow;
        }
      }
    } finally {
      await file.close();
      client.close(force: true);
    }
  };

  /// Resolves [spec] to its staged file, staging it first when absent.
  /// [onDownload] hears a download's progress, first with nothing received,
  /// and is never called when the file is already on disk. A download goes
  /// to a temp file renamed on success, so an interrupted one never leaves
  /// a partial file that a later start would trust as the model.
  Future<String> ensureStaged(LlmModelSpec spec,
      {void Function(int received, int? total)? onDownload}) async {
    final dir = await _supportDirResolver();
    final runtimePath = '${dir.path}/${spec.fileName}';
    final runtimeFile = File(runtimePath);
    if (await runtimeFile.exists()) {
      return runtimePath;
    }
    await runtimeFile.parent.create(recursive: true);

    switch (spec.source) {
      case LlmModelSource.publicDownload:
        final uri = spec.downloadUri;
        if (uri == null) {
          throw MissingLlmModelException(
            fileName: spec.fileName,
            triedSource:
                'publicDownload requested but spec.downloadUri is null',
          );
        }
        final temp = File('$runtimePath.part');
        try {
          onDownload?.call(0, null);
          await _downloadToFile(uri, temp, onDownload ?? (_, __) {});
          await temp.rename(runtimePath);
          return runtimePath;
        } catch (e) {
          try {
            if (await temp.exists()) await temp.delete();
          } catch (_) {
            // Best effort; the next attempt overwrites it.
          }
          throw MissingLlmModelException(
            fileName: spec.fileName,
            triedSource: 'download from $uri ($e)',
          );
        }
      case LlmModelSource.bundledOnly:
        final assetPath = 'assets/models/${spec.fileName}';
        try {
          final bytes = await _loadAsset(assetPath);
          await runtimeFile.writeAsBytes(bytes, flush: true);
          return runtimePath;
        } catch (e) {
          throw MissingLlmModelException(
            fileName: spec.fileName,
            triedSource: 'bundled asset "$assetPath" ($e)',
          );
        }
    }
  }
}
