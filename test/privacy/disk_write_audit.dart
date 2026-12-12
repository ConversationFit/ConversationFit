import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// Feature modules whose disk/network/read activity the privacy suite
/// attributes and polices. A stack trace is matched against the
/// `package:conversationfit/features/<module>/` URI form Dart emits for
/// project sources; the first match wins, and a stack from none of them
/// returns null (a non-audited call site — e.g. the test harness itself,
/// or a plugin). Shared by [RecordedWrite], `RecordedNetworkCall`
/// (network_audit.dart), and `RecordedRead` (nui_read_audit.dart) so
/// the audited-module list is defined in exactly one place.
///
/// The list is:
///   - `audio_capture` — the RAM ring buffer + mic recorder.
///   - `stt`           — WAV handoff to whisper_ggml (the `stt_inbox/`
///                       ephemeral-disk allowlist) + model download.
///   - `comprehension` — the LLM classifier + model download.
///   - `NUIs`     — NUI-bundle writer/encoder/reader (the only
///                       sanctioned audio-bearing disk location, under
///                       `<app-private>/incidents/`).
///
/// Deliberately EXCLUDED, and why:
///   - `settings` — `settings.json` is plain configuration metadata (windows,
///     model selects, the persistence toggle), never audio or transcript
///     text; it has its own tests and is not part of the audio-bearing disk
///     surface this audit guards.
///   - `storage`  — the encrypted analysis metadata store is metadata-only by
///     construction and covered exhaustively by metadata_store_audit_test.dart;
///     its SQLCipher writes go through native code, not `dart:io`, so this
///     IOOverrides audit cannot see them regardless.
String? attributeModule(String stackTrace) {
  const modules = ['audio_capture', 'stt', 'comprehension', 'nuis'];
  for (final module in modules) {
    if (stackTrace.contains('package:conversationfit/features/$module/')) {
      return module;
    }
  }
  return null;
}

/// One recorded write to disk during an audit run.
class RecordedWrite {
  final String path;
  final String stackTrace;

  const RecordedWrite({required this.path, required this.stackTrace});

  /// Module attribution from the stack trace — see [attributeModule].
  /// Returns null when the write does not appear to come from any of the
  /// audited modules.
  String? get attributedModule => attributeModule(stackTrace);
}

/// Records every File write inside an [IOOverrides.runZoned] block.
/// Forwards reads and lifecycle ops to a real File so the production
/// pipeline runs end-to-end while being observed.
final class DiskWriteAudit extends IOOverrides {
  /// Path-prefixes PERMITTED to be written from the audited module
  /// paths. Per `relax-stt-no-disk-invariant`, the only allowlisted
  /// directory is the STT inbox; anything else from an audited
  /// module is a violation.
  final List<String> allowedPathPrefixes;

  /// All writes the audit saw, attributed or not.
  final List<RecordedWrite> writes = [];

  DiskWriteAudit({required this.allowedPathPrefixes});

  /// Writes attributed to an audited module that fall outside
  /// [allowedPathPrefixes]. Empty list = no violations.
  List<RecordedWrite> get violations => writes
      .where((w) =>
          w.attributedModule != null &&
          !allowedPathPrefixes.any(w.path.startsWith))
      .toList();

  @override
  File createFile(String path) =>
      _AuditedFile(path, this, super.createFile(path));

  void _record(String path) {
    writes.add(RecordedWrite(
      path: path,
      stackTrace: StackTrace.current.toString(),
    ));
  }
}

/// Wrapper around `dart:io` [File] that records writes against the
/// audit and forwards everything else to a real File. Read + lifecycle
/// methods (`exists`, `delete`, `parent`, etc.) are forwarded
/// transparently so the pipeline genuinely runs. Any File method not
/// listed here will fall into `noSuchMethod` and throw a descriptive
/// error pointing at this class for extension.
class _AuditedFile implements File {
  final String _path;
  final File _delegate;
  final DiskWriteAudit _audit;

  /// [delegate] must be a "raw" File obtained outside this override
  /// (see [DiskWriteAudit.createFile]) — constructing `File(path)` here
  /// would re-enter our own override and stack-overflow.
  _AuditedFile(this._path, this._audit, this._delegate);

  // ---- Writes — recorded, then forwarded ----

  @override
  Future<File> writeAsBytes(
    List<int> bytes, {
    FileMode mode = FileMode.write,
    bool flush = false,
  }) async {
    _audit._record(_path);
    await _delegate.writeAsBytes(bytes, mode: mode, flush: flush);
    return this;
  }

  @override
  void writeAsBytesSync(
    List<int> bytes, {
    FileMode mode = FileMode.write,
    bool flush = false,
  }) {
    _audit._record(_path);
    _delegate.writeAsBytesSync(bytes, mode: mode, flush: flush);
  }

  @override
  Future<File> writeAsString(
    String contents, {
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) async {
    _audit._record(_path);
    await _delegate.writeAsString(
      contents,
      mode: mode,
      encoding: encoding,
      flush: flush,
    );
    return this;
  }

  @override
  void writeAsStringSync(
    String contents, {
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) {
    _audit._record(_path);
    _delegate.writeAsStringSync(
      contents,
      mode: mode,
      encoding: encoding,
      flush: flush,
    );
  }

  @override
  IOSink openWrite({
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
  }) {
    _audit._record(_path);
    return _delegate.openWrite(mode: mode, encoding: encoding);
  }

  /// Recorded as a write of BOTH the source and destination path: a rename
  /// is the atomic-replace commit point (see
  /// `NuiTranscriptionService.transcribeBundle`'s `.tmp` + `rename`
  /// pattern) — content only lands at [newPath] the instant this
  /// call succeeds, so the destination must be checked against the
  /// allowlist exactly like any other write. The returned file is wrapped
  /// so a caller that keeps using the post-rename [File] handle stays
  /// audited too.
  @override
  Future<File> rename(String newPath) async {
    _audit._record(_path);
    final renamed = await _delegate.rename(newPath);
    _audit._record(newPath);
    return _AuditedFile(newPath, _audit, renamed);
  }

  // ---- Reads + lifecycle — pass through unrecorded ----

  @override
  String get path => _path;

  @override
  Directory get parent => _delegate.parent;

  @override
  Future<bool> exists() => _delegate.exists();

  @override
  bool existsSync() => _delegate.existsSync();

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) =>
      _delegate.delete(recursive: recursive);

  @override
  void deleteSync({bool recursive = false}) =>
      _delegate.deleteSync(recursive: recursive);

  @override
  Future<int> length() => _delegate.length();

  @override
  int lengthSync() => _delegate.lengthSync();

  @override
  Future<Uint8List> readAsBytes() => _delegate.readAsBytes();

  @override
  Uint8List readAsBytesSync() => _delegate.readAsBytesSync();

  @override
  Future<String> readAsString({Encoding encoding = utf8}) =>
      _delegate.readAsString(encoding: encoding);

  @override
  String readAsStringSync({Encoding encoding = utf8}) =>
      _delegate.readAsStringSync(encoding: encoding);

  @override
  dynamic noSuchMethod(Invocation invocation) {
    throw UnsupportedError(
      'DiskWriteAudit._AuditedFile does not implement '
      'File.${_memberName(invocation)}; extend the audit class to '
      'forward this method explicitly.',
    );
  }
}

String _memberName(Invocation invocation) {
  final raw = invocation.memberName.toString();
  return raw.startsWith('Symbol("')
      ? raw.substring(8, raw.length - 2)
      : raw;
}
