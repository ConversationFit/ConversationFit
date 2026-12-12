import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

/// The bound of an after-stop pass that has not finished, kept on disk so a
/// pass the OS killed with the process resumes at the next app start.
///
/// Holds one instant: the start of the earliest session whose pass is
/// unfinished. It is written when a pass starts and cleared when the pass
/// ran to completion; a pass that yielded to capture leaves it. A missing,
/// unreadable or corrupt file reads as no pending pass. Never throws.
class PendingPassStore {
  final Future<Directory> Function() _supportDirResolver;

  PendingPassStore({Future<Directory> Function()? supportDirResolver})
      : _supportDirResolver =
            supportDirResolver ?? getApplicationSupportDirectory;

  Future<File> _file() async =>
      File('${(await _supportDirResolver()).path}/pending_pass.json');

  /// The pending bound, or null when no pass is pending.
  Future<DateTime?> read() async {
    try {
      final file = await _file();
      if (!await file.exists()) return null;
      final json = jsonDecode(await file.readAsString());
      if (json is! Map<String, dynamic>) return null;
      final since = json['since'];
      return since is String ? DateTime.tryParse(since)?.toUtc() : null;
    } catch (_) {
      return null;
    }
  }

  /// Records [since] as pending; an earlier bound already stored is kept.
  Future<void> mark(DateTime since) async {
    try {
      final stored = await read();
      final bound = stored != null && stored.isBefore(since.toUtc())
          ? stored
          : since.toUtc();
      final file = await _file();
      final tmp = File('${file.path}.tmp');
      await tmp.writeAsString(
          jsonEncode({'since': bound.toIso8601String()}), flush: true);
      await tmp.rename(file.path);
    } catch (_) {}
  }

  Future<void> clear() async {
    try {
      final file = await _file();
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }
}
