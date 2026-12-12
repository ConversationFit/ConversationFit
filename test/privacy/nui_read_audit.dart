import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'disk_write_audit.dart' show attributeModule;

/// Feature modules that own an outbound-network (`HttpClient`) code path.
/// None of these should read from `incidents/` — an NUI
/// bundle read attributed to one of them is exactly the "a network-capable
/// module could exfiltrate a bundle" shape the invariant forbids.
///
///   - `stt`           — `SttModelStore` constructs an `HttpClient` to
///                       download whisper GGML variants.
///   - `comprehension` — `LlmModelStore` constructs an `HttpClient` to
///                       download the Gemma model.
///   - `audio_capture` — no `HttpClient` today, but it handles raw PCM;
///                       included as defence-in-depth (nothing outside the
///                       `NUIs` module itself has any business reading
///                       the bundle tree).
///
/// The `NUIs` module (writer/reader/player) is the ONLY sanctioned
/// reader of its own tree, so it is deliberately absent here.
const Set<String> networkCapableModules = {
  'stt',
  'comprehension',
  'audio_capture',
};

/// One recorded file-open-for-read under the NUIs tree during an
/// audit run.
class RecordedRead {
  final String path;
  final String stackTrace;

  const RecordedRead({required this.path, required this.stackTrace});

  /// Module attribution from the stack trace — see [attributeModule].
  String? get attributedModule => attributeModule(stackTrace);
}

/// Records every file read whose path falls under [nuisRootPrefix]
/// inside an [IOOverrides.runZoned] block, attributing each to the feature
/// module whose frame appears on the stack. The no-network suite
/// uses this to prove the amended invariant's read clause: with persisted
/// NUIs present, every reader of the bundle tree is the `NUIs`
/// module itself (or test code) — never a network-capable module.
///
/// Writes and lifecycle ops are forwarded to a real File unrecorded (this
/// audit only cares about reads); reads land on real bundle files so the
/// production reader genuinely runs while being observed. Reads OUTSIDE the
/// NUIs tree (e.g. model files, the settings JSON) are forwarded
/// without being recorded — only the bundle tree is in scope here.
final class NuiReadAudit extends IOOverrides {
  /// Absolute path prefix of the NUIs tree (e.g. `<tmp>/incidents/`).
  /// Only reads whose path starts with this are recorded.
  final String nuisRootPrefix;

  /// Every read the audit saw under [nuisRootPrefix], attributed or not.
  final List<RecordedRead> reads = [];

  NuiReadAudit({required this.nuisRootPrefix});

  /// Reads under the NUIs tree attributed to a [networkCapableModules]
  /// module — any non-empty list is a violation of the amended no-network
  /// invariant's "no network-capable module reads from `incidents/`" clause.
  List<RecordedRead> get forbiddenReads => reads
      .where((r) => networkCapableModules.contains(r.attributedModule))
      .toList();

  @override
  File createFile(String path) =>
      _ReadAuditedFile(path, this, super.createFile(path));

  void _recordRead(String path) {
    if (!path.startsWith(nuisRootPrefix)) return;
    reads.add(RecordedRead(
      path: path,
      stackTrace: StackTrace.current.toString(),
    ));
  }
}

/// Wrapper around `dart:io` [File] that records READS against the audit
/// (the mirror of disk_write_audit.dart's `_AuditedFile`, which records
/// writes) and forwards everything else to a real File.
class _ReadAuditedFile implements File {
  final String _path;
  final File _delegate;
  final NuiReadAudit _audit;

  _ReadAuditedFile(this._path, this._audit, this._delegate);

  // ---- Reads — recorded, then forwarded ----

  @override
  Future<Uint8List> readAsBytes() {
    _audit._recordRead(_path);
    return _delegate.readAsBytes();
  }

  @override
  Uint8List readAsBytesSync() {
    _audit._recordRead(_path);
    return _delegate.readAsBytesSync();
  }

  @override
  Future<String> readAsString({Encoding encoding = utf8}) {
    _audit._recordRead(_path);
    return _delegate.readAsString(encoding: encoding);
  }

  @override
  String readAsStringSync({Encoding encoding = utf8}) {
    _audit._recordRead(_path);
    return _delegate.readAsStringSync(encoding: encoding);
  }

  @override
  Stream<List<int>> openRead([int? start, int? end]) {
    _audit._recordRead(_path);
    return _delegate.openRead(start, end);
  }

  // ---- Writes + lifecycle — pass through unrecorded ----

  @override
  String get path => _path;

  @override
  Directory get parent => _delegate.parent;

  @override
  Future<bool> exists() => _delegate.exists();

  @override
  bool existsSync() => _delegate.existsSync();

  @override
  Future<File> writeAsBytes(
    List<int> bytes, {
    FileMode mode = FileMode.write,
    bool flush = false,
  }) =>
      _delegate.writeAsBytes(bytes, mode: mode, flush: flush);

  @override
  void writeAsBytesSync(
    List<int> bytes, {
    FileMode mode = FileMode.write,
    bool flush = false,
  }) =>
      _delegate.writeAsBytesSync(bytes, mode: mode, flush: flush);

  @override
  Future<File> writeAsString(
    String contents, {
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) =>
      _delegate.writeAsString(contents,
          mode: mode, encoding: encoding, flush: flush);

  @override
  void writeAsStringSync(
    String contents, {
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) =>
      _delegate.writeAsStringSync(contents,
          mode: mode, encoding: encoding, flush: flush);

  @override
  Future<int> length() => _delegate.length();

  @override
  int lengthSync() => _delegate.lengthSync();

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) =>
      _delegate.delete(recursive: recursive);

  @override
  void deleteSync({bool recursive = false}) =>
      _delegate.deleteSync(recursive: recursive);

  @override
  dynamic noSuchMethod(Invocation invocation) {
    throw UnsupportedError(
      'NUIReadAudit._ReadAuditedFile does not implement '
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
