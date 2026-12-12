import 'package:flutter/foundation.dart' show debugPrint;

import '../comprehension/comprehension_classifier.dart' show Classification;
import '../storage/analysis_store.dart';
import '../stt/stt_engine.dart' show SttResult;
import 'cycle_flagger.dart';
import 'session_recorder.dart';

/// The same verdict call the live path makes
/// (`ComprehensionDispatcher.classify`): reliability gate first, then the
/// classifier. Injected so a test can answer without a model.
typedef RedetectClassify = Future<Classification> Function(
  SttResult transcript, {
  Duration? detectedSpeech,
});

/// Re-runs the live detection on a recorded cycle's review transcript after
/// the session.
///
/// A cycle the live pass judged clean (or could not trust) on a poor live
/// transcript may read as trouble on the better one. When it does, the cycle
/// becomes an NUI bundle through [CycleFlagger.flagRedetected], marked
/// `decision.reason: found_after_session`.
///
/// Never duplicates: a cycle that fired live, or that already has a bundle
/// ([CycleNuiLinker], the lookup History uses), is left alone, so a second
/// pass over the same cycle writes nothing.
class CycleRedetector {
  final RedetectClassify _classify;
  final CycleFlagger _flagger;
  final CycleNuiLinker _linker;
  final Future<AnalysisStore> Function() _store;

  CycleRedetector({
    required RedetectClassify classify,
    required CycleFlagger flagger,
    required CycleNuiLinker linker,
    required Future<AnalysisStore> Function() store,
  })  : _classify = classify,
        _flagger = flagger,
        _linker = linker,
        _store = store;

  /// Whether [cycle] is worth a second look: it holds speech, no NUI came
  /// of it live, and it was not stopped by the speech gate.
  static bool isCandidate(RecordedCycle cycle) {
    if (cycle.outcome == SessionRecorder.outcomeFired ||
        cycle.outcome == SessionRecorder.outcomeSpeechGated) {
      return false;
    }
    final speech = cycle.detectedSpeech;
    // The live Silero measurement stored with the cycle; none stored means
    // it was not measured, which does not rule speech out.
    return speech == null || speech >= minSpeech;
  }

  /// Same bar as the live gate (`DetectionEngine.minSpeechForClassify`).
  static const Duration minSpeech = Duration(seconds: 2);

  /// Judges [transcript] (the cycle's review transcript, headerless) and
  /// returns the name of the bundle it created, or null when nothing was
  /// created. Never throws: a failure is logged and counts as nothing found.
  Future<String?> redetect(RecordedCycle cycle, String transcript) async {
    try {
      if (!isCandidate(cycle)) return null;
      if (transcript.trim().isEmpty) return null;
      if (await _linker.findFor(cycle) != null) return null;
      final verdict = await _classify(
        SttResult(transcript: transcript, latencyMs: 0),
        detectedSpeech: cycle.detectedSpeech,
      );
      if (!verdict.trouble) return null;
      final result = await _flagger.flagRedetected(
        cycle: cycle,
        classification: verdict,
        transcript: transcript,
        store: await _store(),
      );
      return result?.bundleName;
    } catch (e, s) {
      debugPrint('CycleRedetector: ${cycle.ref.cycleName} failed: $e\n$s');
      return null;
    }
  }
}
