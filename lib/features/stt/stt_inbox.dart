import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'stt_serial.dart';

/// Directory name allowlisted by the no-disk-write privacy test for the
/// STT module's temporary WAV handoff to whisper_ggml.
const String sttInboxDirName = 'stt_inbox';

/// Owns the allowlisted directory `<cacheDir>/stt_inbox/`. All file
/// activity in the STT module's hot path goes through this class so the
/// no-disk test's allowlist check has a single point to verify.
class SttInbox {
  /// Test seam — override the cache-directory resolver.
  final Future<Directory> Function() _cacheDirResolver;

  /// The STT serial chain [clearAll] queues on, so a sweep can never unlink
  /// a WAV a concurrent transcription just staged. Defaults to
  /// [SttSerialChain.shared] — the same chain [WhisperSttEngine] runs its
  /// transcriptions on in production. Tests inject a fresh chain shared with
  /// the engine under test.
  final SttSerialChain _chain;

  SttInbox({
    Future<Directory> Function()? cacheDirResolver,
    SttSerialChain? chain,
  })  : _cacheDirResolver =
            cacheDirResolver ?? getApplicationCacheDirectory,
        _chain = chain ?? SttSerialChain.shared;

  Future<Directory> _inbox() async {
    final cache = await _cacheDirResolver();
    final inbox = Directory('${cache.path}/$sttInboxDirName');
    if (!await inbox.exists()) {
      await inbox.create(recursive: true);
    }
    return inbox;
  }

  /// Writes [wavBytes] to `<inbox>/audio.wav` and returns the absolute
  /// path. Caller is responsible for invoking [clearAll] before the
  /// inference call returns.
  Future<String> stageWav(List<int> wavBytes) async {
    final dir = await _inbox();
    final path = '${dir.path}/audio.wav';
    await File(path).writeAsBytes(wavBytes, flush: true);
    return path;
  }

  /// Unlinks every file in the inbox directory. Idempotent. Called
  /// after every transcription (success, error, or timeout) and at app
  /// startup / FG-service stop to clear stale files left by a crash.
  ///
  /// Runs on the [SttSerialChain] so a stale-inbox sweep (startup / service
  /// stop) can never delete a WAV a concurrent transcription is mid-way
  /// through. The per-transcription cleanup call from
  /// [WhisperSttEngine.transcribe]'s `finally` re-enters that same chain from
  /// inside the transcription's own work item; the chain's reentrancy runs it
  /// inline rather than deadlocking on the tail the transcription still holds.
  Future<void> clearAll() {
    return _chain.run(_clearAllLocked);
  }

  Future<void> _clearAllLocked() async {
    final dir = await _inbox();
    if (!await dir.exists()) return;
    await for (final entry in dir.list(followLinks: false)) {
      if (entry is File) {
        try {
          await entry.delete();
        } catch (_) {
          // Best-effort cleanup; the next transcription will overwrite.
        }
      }
    }
  }

  /// Returns true iff the inbox directory contains no files. The
  /// no-disk test asserts this after every call.
  Future<bool> isEmpty() async {
    final dir = await _inbox();
    if (!await dir.exists()) return true;
    await for (final entry in dir.list(followLinks: false)) {
      if (entry is File) return false;
    }
    return true;
  }
}
