import '../stt/stt_engine.dart';

class Classification {
  final bool trouble;
  final String source;
  final int latencyMs;

  /// What the verdict was based on, or null when there was nothing to record.
  ///
  /// For an LLM verdict this is the quoted transcript phrase **after** it was
  /// verified to occur in the transcript — an unverified claim never
  /// reaches here, because a TROUBLE whose quote fails verification is
  /// downgraded to not-trouble. For a rule-fallback verdict it is the cue that
  /// matched. Always null when [trouble] is false.
  ///
  /// This is what makes a stored NUI reviewable: without it, an
  /// auto-detected bundle records a verdict with no way to see what produced
  /// it.
  final String? evidence;

  /// Why this classification did not come from the LLM, or null when there is
  /// nothing to explain (an `llm` verdict, a speech-gated cycle).
  ///
  /// [source] alone says only THAT the rule classifier answered, and the
  /// rule classifier answers for reasons that mean very different things:
  /// the LLM was still busy with an earlier cycle (`llm_busy`), it was asked
  /// and ran out of time (`llm_timeout`), or it answered with no recognisable
  /// verdict token (`llm_unparseable`). Values are the `reason*` constants in
  /// `comprehension_dispatcher.dart`.
  ///
  /// Without this, a device where the LLM is merely slow and one where the
  /// single-flight gate is permanently closed produce the same field on every
  /// stored bundle, which is exactly the ambiguity the source field was added
  /// to remove.
  final String? reason;

  /// What the LLM answered, as a class: `no`, `trouble` (verified), `rejected`
  /// (trouble whose quoted evidence failed verification), `timeout`, `busy`
  /// or `unparseable`. Null when no LLM stage applied. Never holds text.
  final String? llmVerdict;

  /// Whether the rule classifier matched a cue: `hit` or `miss`, null when it
  /// did not run.
  final String? ruleVerdict;

  const Classification({
    required this.trouble,
    required this.source,
    required this.latencyMs,
    this.evidence,
    this.reason,
    this.llmVerdict,
    this.ruleVerdict,
  });
}

/// Trouble-understanding classifier contract. Production (§5) runs the
/// small on-device LLM picked by spike `s1_llm_perf` with a deterministic
/// rule classifier on timeout.
abstract class ComprehensionClassifier {
  Future<Classification> classify(SttResult stt);
}
