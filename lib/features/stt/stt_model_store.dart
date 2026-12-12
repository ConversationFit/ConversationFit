import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart' show rootBundle;
import 'package:whisper_ggml/whisper_ggml.dart';

import 'stt_config.dart';

/// Thrown when the configured STT model file is not present on disk and
/// cannot be staged from any of the spec's permitted sources. Spec
/// (Requirement 2 "Missing model file fails loud") requires a descriptive
/// message identifying the missing file.
class MissingSttModelException implements Exception {
  final String stagedFileName;
  final List<String> triedSources;

  const MissingSttModelException({
    required this.stagedFileName,
    required this.triedSources,
  });

  @override
  String toString() =>
      'MissingSttModelException: STT model "$stagedFileName" not '
      'available. Tried: ${triedSources.join(", ")}. Pre-stage the '
      "file at the WhisperController's model directory, or wire a "
      'permitted source before starting capture.';
}

/// Resolves an [SttModelSpec] to a staged file path that
/// [WhisperController] picks up via `getPath(model)`. Each
/// [SttModelSource] has exactly one acquisition path; the store does
/// not mix sources or fall back between them.
///
/// * `publicDownload` → already-on-disk, else HuggingFace download. Fail
///   loud if download cannot complete.
/// * `bundledOnly`    → already-on-disk, else bundled asset. Fail loud
///   if the asset is not present.
///
/// `whisper_ggml` only ever reads its one fixed
/// [SttModelSpec.whisperGgmlFileName] slot, so selecting a variant is a
/// two-step process: stage the variant under its own
/// [SttModelSpec.stagedFileName] (per the rules above), then MOVE
/// (rename) it into the fixed slot if it isn't already the slot's active
/// occupant, so a model occupies its size once on disk. A
/// `<slot>.variant` marker file records which quantization currently
/// occupies the slot, so re-selecting the active variant is a no-op and
/// a slot holding the variant counts as staged. The move consumes the
/// staged file: switching to another quantization later downloads that
/// variant again, and the previous occupant is replaced. A slot left over
/// from before the marker existed has no marker and is treated
/// as an unknown occupant — overwritten by whatever is selected next.
///
/// Housekeeping runs once per directory and process, on first use: a
/// staged file duplicating the variant the slot already holds (left by
/// the former copy activation) is deleted, and so are `ggml-*.bin` files
/// (with their `.variant` and temp files) that belong to no
/// [WhisperModel] variant. Nothing else in the directory is touched.
///
/// All side-effects are confined to the model directory; nothing touches
/// the STT inbox or the audio pipeline.
class SttModelStore {
  /// Test seam — override the asset loader.
  final Future<List<int>> Function(String assetPath) _loadAsset;

  /// Test seam — override the resolved model directory so the store
  /// can run without `path_provider`'s platform channel.
  final Future<String> Function() _modelDirResolver;

  /// Test seam — override the model fetcher. Production streams the URL
  /// straight to [target] via `dart:io` `HttpClient`.
  ///
  /// This is a FILE sink rather than a bytes-returning call on purpose. The
  /// previous bytes seam buffered the whole model in RAM and then wrote it,
  /// which cost roughly eight times the file size once the chunks were
  /// flattened into a growable `List<int>` of boxed elements. `small`
  /// (181 MB) survived that; `medium` (514 MB) did not, and failed on device
  /// with "Out of Memory" the first time it was selected.
  /// Streaming keeps the peak at one chunk regardless of model size.
  final Future<void> Function(
      Uri url, File target, void Function(int received, int? total) onProgress)
      _downloadToFile;

  /// Longest wait for the next piece of a download (or for the server to
  /// answer) before it fails. A download that keeps receiving data runs as
  /// long as it needs, so a slow first download still completes; one that
  /// stalls fails start instead of holding it without end.
  static const Duration downloadIdleTimeout = Duration(seconds: 60);

  SttModelStore({
    Future<List<int>> Function(String assetPath)? loadAsset,
    Future<String> Function()? modelDirResolver,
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
        _modelDirResolver =
            modelDirResolver ?? (() => WhisperController.getModelDir()),
        // The bytes seam is kept for the many tests that inject a small
        // canned payload; it is adapted onto the file seam so production and
        // tests travel the same staging path.
        _downloadToFile = downloadToFile ??
            (downloadBytes != null
                ? ((Uri url, File target, _) async =>
                    target.writeAsBytes(await downloadBytes(url), flush: true))
                : streamingDownload(idleTimeout));

  /// The production download, public for its own tests: the model URL
  /// is fixed by the spec.
  @visibleForTesting
  static Future<void> Function(
          Uri url, File target, void Function(int, int?) onProgress)
      streamingDownload(Duration idle) =>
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

  /// Whether [spec]'s model file is already on disk, so staging it needs no
  /// download.
  Future<bool> isStaged(SttModelSpec spec) async {
    final dir = await _modelDirResolver();
    await _housekeep(dir);
    if (await File('$dir/${spec.stagedFileName}').exists()) return true;
    final slot = File('$dir/${spec.whisperGgmlFileName}');
    final marker = File('${slot.path}.variant');
    return await slot.exists() &&
        await marker.exists() &&
        (await marker.readAsString()).trim() == spec.quantization.fileSuffix;
  }

  /// Resolve [spec] to the absolute path of the runtime's fixed model
  /// slot ([SttModelSpec.whisperGgmlFileName]) that [WhisperController]
  /// reads via `getPath(spec.model)`, staging and activating [spec]'s
  /// variant there first if it isn't already the slot's active occupant.
  ///
  /// Activation is a no-op when the `<slot>.variant` marker already names
  /// this quantization and the slot file exists — no staging seam is
  /// consulted in that case. Otherwise the variant is staged (see
  /// [_stageVariant]) and moved into the slot, and the marker is
  /// rewritten to the newly-active quantization.
  ///
  /// Crash-safety: the marker is deleted before the slot is replaced,
  /// and rewritten only after the rename succeeds. So a crash mid-swap
  /// never leaves a marker naming a variant that is no longer what's in
  /// the slot — worst case it lands in the "slot without marker" state,
  /// which is already handled as an unknown occupant and self-corrects
  /// on the next call.
  ///
  /// [onDownload] hears a download's progress, first with nothing received,
  /// so a caller can say that a download runs; it is never called when the
  /// file is already on disk.
  Future<String> ensureStaged(SttModelSpec spec,
      {void Function(int received, int? total)? onDownload}) async {
    final dir = await _modelDirResolver();
    await _housekeep(dir);
    final slotFile = File('$dir/${spec.whisperGgmlFileName}');
    final markerFile = File('${slotFile.path}.variant');

    Future<bool> slotHoldsVariant() async =>
        await markerFile.exists() &&
        (await markerFile.readAsString()).trim() ==
            spec.quantization.fileSuffix &&
        await slotFile.exists();

    if (await slotHoldsVariant()) return slotFile.path;

    final stagedPath = await _stageVariant(spec, dir, onDownload);
    // Activation is serialized in-process: two stores over one directory
    // may finish staging the same spec together, and only one can move the
    // single staged file.
    final previous = _activationTail;
    final done = Completer<void>();
    _activationTail = done.future;
    try {
      await previous;
      if (await slotHoldsVariant()) {
        // A concurrent attempt already activated this variant.
        final leftover = File(stagedPath);
        if (await leftover.exists()) await leftover.delete();
        return slotFile.path;
      }
      await slotFile.parent.create(recursive: true);
      if (await markerFile.exists()) {
        await markerFile.delete();
      }
      await File(stagedPath).rename(slotFile.path);
      await markerFile.writeAsString(spec.quantization.fileSuffix,
          flush: true);
      return slotFile.path;
    } finally {
      done.complete();
    }
  }

  static Future<void> _activationTail = Future<void>.value();

  /// Model directories already housekept by this process.
  static final Set<String> _housekept = <String>{};

  static final RegExp _modelFilePattern =
      RegExp(r'^ggml-(.+?)\.bin(\.variant|\.part|\.\d+\.\d+\.part)?$');

  /// Whether `ggml-<base>.bin` is a slot or staged file of a current model.
  static bool _isCurrentModelBase(String base) {
    for (final model in WhisperModel.values) {
      final name = model.modelName;
      if (base == name) return true;
      for (final q in SttQuantization.values) {
        if (base == '$name-${q.fileSuffix}') return true;
      }
    }
    return false;
  }

  /// One-time cleanup of [dir], best effort. Deletes a staged file that
  /// duplicates the variant its slot holds (legacy copy activation) and
  /// `ggml-*.bin` files, with their `.variant` and temp files, that belong
  /// to no current model. Anything not named like a model file is left alone.
  Future<void> _housekeep(String dir) async {
    if (!_housekept.add(dir)) return;
    try {
      final directory = Directory(dir);
      if (!await directory.exists()) return;
      final entries = await directory.list().toList();
      for (final entry in entries) {
        if (entry is! File) continue;
        final name = entry.path.split(Platform.pathSeparator).last;
        final match = _modelFilePattern.firstMatch(name);
        if (match == null) continue;
        if (_isCurrentModelBase(match.group(1)!)) continue;
        try {
          await entry.delete();
        } catch (_) {}
      }
      for (final model in WhisperModel.values) {
        final slot = File('$dir/ggml-${model.modelName}.bin');
        final marker = File('${slot.path}.variant');
        try {
          if (!await slot.exists() || !await marker.exists()) continue;
          final variant = (await marker.readAsString()).trim();
          final staged = File('$dir/ggml-${model.modelName}-$variant.bin');
          if (await staged.exists()) await staged.delete();
        } catch (_) {}
      }
    } catch (_) {
      // Best effort; leftovers only cost disk space.
    }
  }

  /// Per-process, monotonically increasing; combined with [pid] this
  /// makes every staging attempt's temp file name unique (see
  /// [_stageVariant]), including two attempts started back-to-back within
  /// the same millisecond.
  static int _tempSeq = 0;

  /// Matches `<staged>.<pid>.<seq>.part` and captures the pid.
  static final RegExp _tempPattern = RegExp(r'\.(\d+)\.\d+\.part$');

  /// Deletes temps left behind by downloads a killed process never
  /// finished; an interrupted `medium` fetch can strand most of 514 MB.
  /// Every store instance lives in the one app process, so a temp whose
  /// embedded pid differs from ours is provably from a dead run. Same-pid
  /// temps may belong to a live concurrent staging attempt and are left
  /// alone. The legacy fixed `.part` name (pre-unique-temp builds) is also
  /// dead by construction: nothing writes it anymore.
  Future<void> _sweepDeadTemps(File stagedFile) async {
    final legacy = File('${stagedFile.path}.part');
    try {
      if (await legacy.exists()) await legacy.delete();
    } catch (_) {
      // Best effort; an undeletable orphan changes nothing.
    }
    await for (final entry in stagedFile.parent.list()) {
      if (entry is! File) continue;
      if (!entry.path.startsWith('${stagedFile.path}.')) continue;
      final match = _tempPattern.firstMatch(entry.path);
      if (match == null) continue;
      if (int.tryParse(match.group(1)!) == pid) continue;
      try {
        await entry.delete();
      } catch (_) {
        // Best effort; an undeletable orphan changes nothing.
      }
    }
  }

  /// Stages [spec]'s own per-variant file ([SttModelSpec.stagedFileName])
  /// from its single permitted source, short-circuiting if it is already
  /// on disk. Never touches the fixed runtime slot — that's
  /// [ensureStaged]'s job once this returns.
  Future<String> _stageVariant(SttModelSpec spec, String dir,
      void Function(int received, int? total)? onDownload) async {
    final stagedFile = File('$dir/${spec.stagedFileName}');
    if (await stagedFile.exists()) {
      return stagedFile.path;
    }
    await stagedFile.parent.create(recursive: true);

    switch (spec.source) {
      case SttModelSource.publicDownload:
        // Download into a temp file unique to THIS attempt (pid + a
        // monotonic counter), then rename on success. Two independent
        // SttModelStore instances exist over the same directory
        // (lib/detection_engine.dart, lib/features/nuis/
        // nui_transcription_service.dart), so two attempts can race to
        // stage the same spec. A shared, deterministic `.part` path let
        // one attempt's pre-download cleanup delete the file the other
        // attempt was still writing, and the survivor's rename could then
        // promote a half-written file into the trusted staged path, which
        // the `exists()` short-circuit above would trust forever after. A
        // unique path per attempt means neither can ever touch the
        // other's temp file, so whichever rename wins always promotes a
        // complete download.
        //
        // Stale temps from an interrupted PREVIOUS process run are swept
        // by pid before starting (see [_sweepDeadTemps]); a live peer's
        // temp shares our pid and is never touched.
        await _sweepDeadTemps(stagedFile);
        final temp =
            File('${stagedFile.path}.$pid.${_tempSeq++}.part');
        try {
          onDownload?.call(0, null);
          await _downloadToFile(
              spec.huggingFaceUri, temp, onDownload ?? (_, __) {});
          final expected = spec.expectedBytes;
          if (expected != null && await temp.length() != expected) {
            throw HttpException(
                'size ${await temp.length()} differs from the expected '
                '$expected bytes',
                uri: spec.huggingFaceUri);
          }
          // Another attempt may have already promoted its own (equally
          // complete) download while this one was in flight. Trust it and
          // drop this now-redundant temp rather than re-renaming over it.
          if (await stagedFile.exists()) {
            await temp.delete();
            return stagedFile.path;
          }
          await temp.rename(stagedFile.path);
          return stagedFile.path;
        } catch (e) {
          try {
            if (await temp.exists()) await temp.delete();
          } catch (_) {
            // Best effort. This is always OUR OWN temp; a concurrent
            // peer's temp has a different name and is never touched.
          }
          throw MissingSttModelException(
            stagedFileName: spec.stagedFileName,
            triedSources: [
              'HuggingFace download from ${spec.huggingFaceUri} ($e)',
            ],
          );
        }
      case SttModelSource.bundledOnly:
        final assetPath = 'assets/models/${spec.stagedFileName}';
        try {
          final bytes = await _loadAsset(assetPath);
          await stagedFile.writeAsBytes(bytes, flush: true);
          return stagedFile.path;
        } catch (e) {
          throw MissingSttModelException(
            stagedFileName: spec.stagedFileName,
            triedSources: ['bundled asset "$assetPath" ($e)'],
          );
        }
    }
  }
}
