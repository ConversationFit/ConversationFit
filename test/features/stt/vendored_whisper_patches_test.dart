import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Guards the local patches to the VENDORED whisper binding.
///
/// `third_party/whisper_ggml` is a checked-in copy of an upstream package that
/// carries deliberate local edits. Nothing else in the suite can see them: the
/// native code is compiled by the Android toolchain, so a `pub upgrade`, a
/// re-vendor, or a merge that silently drops one of these lines would leave
/// every host test green while the device regresses.
///
/// So these tests read the vendored source as text and assert the patched
/// lines are still there. A failure here means "the vendored patch is gone",
/// not "the assertion is stale". Restore the patch rather than the assertion,
/// unless the change that removed it says otherwise.
void main() {
  const bindingPath = 'third_party/whisper_ggml/android/src/whisper/main.cpp';

  late String source;

  setUpAll(() {
    final file = File(bindingPath);
    expect(file.existsSync(), isTrue,
        reason: 'vendored whisper binding is missing at $bindingPath');
    source = file.readAsStringSync();
  });

  group('vendored whisper binding patches', () {
    test('non-speech tokens are suppressed', () {
      // Without this the decoder
      // emits invented sound events ("[Musik]", "* Klicken *") that the
      // operator reads as transcript and the classifier can quote as
      // evidence of comprehension trouble.
      expect(source, contains('wparams.suppress_nst = true;'));
    });

    test('the entropy threshold stays raised', () {
      // A repetitive decode must
      // count as a failure and be retried by whisper's own fallback.
      expect(source, contains('wparams.entropy_thold = 2.8f;'));
    });

    test('a null model context is checked before use', () {
      // whisper_init_from_file
      // returns NULL on a missing or corrupt model, and the upstream code
      // handed that straight to whisper_full -> SIGSEGV.
      expect(source, contains('failed to load whisper model: '));
    });

    test('jsonToChar replaces invalid UTF-8 instead of throwing', () {
      // The default dump() error handler is `strict`, which throws
      // type_error.316 on the invalid UTF-8 whisper-tiny emits on noisy
      // speech; that throw used to reach an uncaught std::terminate.
      //
      // Asserts on the functional dump() call itself, not the PATCH
      // comment above it: the comment text alone does not contain this
      // exact call, so a patch that keeps the comment but loses the fix
      // still fails here.
      expect(
        source,
        contains(
          "jsonData.dump(-1, ' ', false, nlohmann::json::error_handler_t::replace)",
        ),
      );
    });

    test('decode is pinned to the fastest cores and the mask restored', () {
      // The patch pins the calling
      // thread (worker threads inherit) to the cores with the highest
      // cpuinfo_max_freq and puts the old mask back in a destructor, so
      // every early return restores it too.
      expect(source, contains('PATCH (conversationfit pin-whisper-to-fast-cores)'));
      expect(source, contains('cpufreq/cpuinfo_max_freq'));
      expect(source, contains('sched_setaffinity(0, sizeof(fast), &fast)'));
      expect(source, contains('sched_setaffinity(0, sizeof(previous), &previous)'));
      expect(source, contains('FastCorePin fastCorePin;'));
      // The pin object lives before the model is loaded.
      expect(source.indexOf('FastCorePin fastCorePin;'),
          lessThan(source.indexOf('whisper_init_from_file_with_params(')));
    });

    test('the request handler can throw instead of terminating', () {
      // Same change: the JSON field access below `transcribe(json)` can throw
      // type_error.302/.316. Upstream marked the function `noexcept`, which
      // turns that throw into std::terminate -> SIGABRT instead of a
      // catchable error result.
      //
      // Regex, not a byte-exact substring: tolerant of parameter renaming
      // and whitespace drift, but still fails the moment `noexcept`
      // reappears on the transcribe signature.
      final noexceptTranscribe =
          RegExp(r'json\s+transcribe\s*\([^)]*\)\s*noexcept');
      expect(noexceptTranscribe.hasMatch(source), isFalse);
    });
  });
}
