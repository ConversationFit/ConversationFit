import 'dart:async';

import 'package:flutter/foundation.dart';

import '../stt/stt_engine.dart';
import 'comprehension_classifier.dart';
import 'evidence.dart';
import 'llm_response_parser.dart';
import 'rule_classifier.dart';
import 'transcript_reliability.dart';

/// Source labels recorded on the [Classification] returned by the
/// dispatcher, allowing outcomes to be attributed to the classifier used.
const String sourceLlm = 'llm';
const String sourceRuleFallback = 'rule_fallback';

/// The LLM answered "no trouble" (or trouble with evidence the verifier
/// rejected) and the rule classifier still matched a cue in the transcript:
/// the cycle is detected on the cue. The reliability gate runs first, so an
/// unreliable transcript never reaches this.
const String sourceRuleComplement = 'rule_complement';

/// Recorded on the [Classification] the live speech gate produces when a
/// cycle's window holds too little speech to be worth transcribing: neither
/// the LLM nor the rule fallback ran.
/// Lets the Overview surface tell a gated cycle apart from a classified one.
const String sourceSpeechGated = 'speech_gated';

/// Recorded when the cycle's transcript carries a speech-to-text failure
/// signature and was therefore never judged: a clause repeated back
/// to back, or a window whose only content was non-speech annotation.
///
/// Distinct from [sourceSpeechGated] on purpose. Both mean "no classifier
/// ran", and they suppress different things: the speech gate answers "nobody
/// was talking", this one answers "the decoder produced text we cannot trust".
/// Folding them together would hide this gate's effect in the field behind an
/// unrelated counter.
const String sourceUnreliableTranscript = 'transcript_unreliable';

/// Values for [Classification.reason]: why a cycle ended up on the rule
/// classifier. [sourceRuleFallback] alone cannot tell these apart, and they
/// mean different things about the device: [reasonLlmBusy] says the LLM never
/// ran for this cycle, [reasonLlmTimeout] says it ran and was too slow,
/// [reasonLlmUnparseable] says it answered with nothing usable. A run of
/// fallbacks is only diagnosable once these are distinguishable.
const String reasonLlmBusy = 'llm_busy';
const String reasonLlmTimeout = 'llm_timeout';
const String reasonLlmUnparseable = 'llm_unparseable';

/// The LLM was not part of this build's pipeline at all
/// (`FeatureFlags.slmClassification` off), so no model was asked and none
/// could have answered. Distinct from [reasonLlmUnparseable], which this
/// state used to borrow: "the model emitted no recognisable verdict" is a
/// statement about a model that ran, and reading it off every single cycle of
/// a flag-off build is a false one. A flag-off session must be readable as
/// such from the data it produces.
const String reasonLlmDisabled = 'llm_disabled';

/// Distinct [Classification.reason] for a cycle the reliability gate stopped
/// because the transcript's word count is implausible for the speech
/// actually detected this cycle: a decoder producing more words than the
/// audio could contain, not a transcript of real speech.
///
/// Recorded alongside the SAME [sourceUnreliableTranscript] source and
/// `GateReason.transcriptUnreliable` the delimited and undelimited repetition
/// loops already use: this is a finer reason on an unchanged
/// gate outcome, not a new stored shape. The loop verdicts set no `reason` at
/// all today, and stay that way: only this newest signal needs one, so a
/// review surface can tell which of the reliability gate's checks fired.
const String reasonImplausibleWordRate = 'implausible_word_rate';

/// Function the dispatcher calls to run the LLM classifier on a
/// single transcript. Returns the bool classification + the wall-clock
/// inference latency in milliseconds. Tests inject a fake; production
/// binds to [GemmaClassifier].
typedef LlmClassifyCall
    = Future<({bool trouble, int latencyMs, String? evidence})> Function(
  String transcript,
);

/// Orchestrates LLM-first, rule-fallback on timeout:
///   - LLM result tagged `source: "llm"`.
///   - On LLM timeout (default 20 s) the rule classifier runs and the
///     result is tagged `source: "rule_fallback"`.
///   - A cycle arriving while the inference slot is held falls back
///     immediately with `reason: "llm_busy"`. The slot can expire or be
///     reset while the earlier inference is still running.
class ComprehensionDispatcher implements ComprehensionClassifier {
  /// The one LLM call this dispatcher may make, or null when no LLM exists in
  /// this build at all (`FeatureFlags.slmClassification` off, gated at
  /// `DetectionEngine.production`'s wiring seam).
  ///
  /// When null, [classify] uses the rule classifier with [reasonLlmDisabled]
  /// without taking the inference slot.
  final LlmClassifyCall? _llmClassify;

  final RuleClassifier _rule;
  final Duration _llmTimeout;

  /// Clock seam, [DateTime.now] in production. Same pattern as
  /// `DetectionEngine` and `NuiWriter`: the slot's stamp and its
  /// hang-escape check are the only wall-clock reads in this class that a
  /// test needs to move, and moving them beats sleeping through them.
  final DateTime Function() _now;

  /// When the inference currently holding the single-flight slot took it, or
  /// null when the slot is free. Set from the instant an inference starts;
  /// cleared when it ACTUALLY finishes, which is not the instant [classify]
  /// stops waiting for it. A timed-out inference keeps computing:
  /// flutter_gemma 0.15.0 can cancel only the streaming path
  /// (`stopGeneration()` forwards to MediaPipe's
  /// `cancelGenerateResponseAsync()`), and [GemmaClassifier] uses the
  /// synchronous `getResponse()`, which has no cancel token at all. The
  /// device finishes that work whatever this class decides.
  ///
  /// So the timeout alone is not a bound on concurrency, only on waiting.
  /// Without this slot a device slower than [_llmTimeout] starts a fresh
  /// inference every cycle on top of the ones still running: sessions stack,
  /// each is slower than the last, and the LLM never wins the race again.
  /// The slot normally allows one inference at a time; [slotHangEscape] and
  /// [reset] can release it while an earlier inference is still running.
  ///
  /// A timestamp rather than a bool because completion is not guaranteed: see
  /// [slotHangEscape].
  DateTime? _llmSlotTakenAt;

  /// Which inference owns the slot. Bumped every time the slot is taken, so
  /// that the detached continuation of an inference whose slot has already
  /// EXPIRED cannot release a slot some later inference now holds. Without
  /// this, one expiry would let two inferences run and the second one's
  /// protection would be gone.
  int _llmSlotOwner = 0;

  ComprehensionDispatcher({
    // Nullable, and deliberately still `required`: a caller must state what it
    // wires, and null says it wires no LLM (see [_llmClassify]).
    required LlmClassifyCall? llmClassify,
    RuleClassifier? rule,
    // A timed-out inference retains the slot until it completes or expires.
    Duration llmTimeout = const Duration(seconds: 20),
    DateTime Function() now = DateTime.now,
  })  : _llmClassify = llmClassify,
        _rule = rule ?? RuleClassifier(),
        _llmTimeout = llmTimeout,
        _now = now;

  /// Expire a slot whose inference never completes, preventing a lost native
  /// reply from disabling the LLM for the rest of the session. The 15-minute
  /// deadline exceeds the maximum configured 600-second cycle interval with
  /// margin for cycle timing differences.
  ///
  /// Expiry can admit another inference while the previous one still runs;
  /// the new owner holds the slot for another full window.
  static const Duration slotHangEscape = Duration(minutes: 15);

  /// True while an inference holds the slot and has not outstayed
  /// [slotHangEscape]. Deliberately does not clear an expired stamp:
  /// [_startLlm] overwrites it when it takes the slot, and leaving the stamp
  /// alone keeps this a pure read.
  bool _llmSlotTaken() {
    final takenAt = _llmSlotTakenAt;
    if (takenAt == null) return false;
    return _now().difference(takenAt) < slotHangEscape;
  }

  /// Free the single-flight slot unconditionally, whatever the inference
  /// holding it is doing.
  ///
  /// The lifecycle counterpart to [slotHangEscape]'s timed release: capture
  /// start and stop are the moments where anything a previous session left
  /// running is irrelevant by definition, so a new session never inherits a
  /// closed gate. `DetectionEngine` calls this alongside its own
  /// `_cycleInFlight` reset. An inference detached across the reset cannot
  /// disturb whatever takes the slot next: taking the slot bumps
  /// [_llmSlotOwner], so the old holder's eventual release is a no-op.
  void reset() {
    _llmSlotTakenAt = null;
  }

  @override
  Future<Classification> classify(
    SttResult stt, {
    // Null means no speech measurement is available; the word-rate check
    // fails open in that case.
    Duration? detectedSpeech,
  }) async {
    // Reliability gate: a transcript showing
    // a whisper failure signature is not evidence about the speaker, so
    // neither the LLM nor the rule fallback may judge it. Running first also
    // saves the inference on a window whose answer could not be trusted.
    // Three signals, in order: annotation-only, repetition (delimited or
    // not), and a word count implausible for the speech actually detected.
    final transcript = stripNonSpeechAnnotations(stt.transcript);
    final annotationOnly =
        transcript.isEmpty && stt.transcript.trim().isNotEmpty;
    if (annotationOnly || hasAnyRepetitionLoop(transcript)) {
      return const Classification(
        trouble: false,
        source: sourceUnreliableTranscript,
        latencyMs: 0,
      );
    }
    if (hasImplausibleWordRate(transcript, detectedSpeech)) {
      return const Classification(
        trouble: false,
        source: sourceUnreliableTranscript,
        latencyMs: 0,
        reason: reasonImplausibleWordRate,
      );
    }
    final llmClassify = _llmClassify;
    if (llmClassify == null) {
      // No model in this build. Not "the model said nothing usable" and not
      // "the model was busy": there was nothing to ask, and the record says so.
      return _runRule(transcript, reasonLlmDisabled);
    }
    if (_llmSlotTaken()) {
      // A previous cycle's inference timed out and is still running on the
      // device. Asking for a second verdict would queue behind the first and
      // make both slower, so this cycle does not ask: the rule classifier
      // answers now, at rule latency.
      debugPrint('ComprehensionDispatcher: LLM still busy, rule fallback');
      return _runRule(transcript, reasonLlmBusy, llmVerdict: 'busy');
    }
    try {
      final llm = await _startLlm(llmClassify, transcript).timeout(_llmTimeout);
      if (!llm.trouble) {
        return _complement(transcript, llm.latencyMs, 'no');
      }
      // Verify quoted evidence against the transcript and this dispatcher's
      // cue lexicon, so LLM and rule decisions use the same cues. Rejected
      // evidence still allows the rule complement to detect a cue.
      final claimed = llm.evidence;
      final verified = claimed == null
          ? null
          : verifiedEvidence(claimed, transcript, cues: _rule);
      if (verified == null) {
        return _complement(transcript, llm.latencyMs, 'rejected');
      }
      return Classification(
        trouble: true,
        source: sourceLlm,
        latencyMs: llm.latencyMs,
        evidence: verified,
        llmVerdict: 'trouble',
      );
    } on TimeoutException {
      return _runRule(transcript, reasonLlmTimeout, llmVerdict: 'timeout');
    } on _LlmUnparseable {
      return _runRule(transcript, reasonLlmUnparseable,
          llmVerdict: 'unparseable');
    }
  }

  /// Take the single-flight slot, start the one permitted inference through
  /// [llmClassify], and attach the continuation that gives the slot back.
  ///
  /// [llmClassify] is passed in rather than read off [_llmClassify] because
  /// the field is nullable and only [classify] has established that this build
  /// has an LLM at all: handing the non-null value down keeps that fact in the
  /// type system instead of re-asserting it with a `!`.
  ///
  /// That continuation drops the outcome on purpose: once [classify] has
  /// timed out and already answered from the rule classifier, a late verdict
  /// has nowhere to go, and a late throw (the unparseable marker, or anything
  /// the plugin raises) belongs to a cycle that was reported as handled
  /// minutes ago.
  ///
  /// `Future.timeout` already drops an error that arrives after the timeout.
  /// This arm keeps that true for the second subscriber: a `then` without an
  /// error arm would report the late error as unhandled.
  /// Both arms do the same one thing: release the slot, if it is still this
  /// inference's to release.
  Future<({bool trouble, int latencyMs, String? evidence})> _startLlm(
    LlmClassifyCall llmClassify,
    String transcript,
  ) {
    final owner = ++_llmSlotOwner;
    _llmSlotTakenAt = _now();
    void releaseSlot() {
      // Only the current owner may release. A predecessor whose slot expired
      // (or was cleared by [reset]) can still complete at any time, and must
      // not hand away a slot that now belongs to a running inference.
      if (_llmSlotOwner == owner) _llmSlotTakenAt = null;
    }

    try {
      final call = llmClassify(transcript);
      unawaited(call.then<void>(
        (_) => releaseSlot(),
        onError: (Object _, StackTrace __) => releaseSlot(),
      ));
      return call;
    } catch (e, s) {
      // A callback that throws synchronously never started an inference, so
      // the slot must not stay taken. The error keeps its original route out
      // of classify(), which is where TimeoutException and the unparseable
      // marker are turned into a fallback.
      releaseSlot();
      return Future.error(e, s);
    }
  }

  /// Distinct cue-bearing clauses in [transcripts], counted with this
  /// dispatcher's lexicon so severity and verdict read the same cues.
  int cueHitCount(Iterable<String> transcripts) =>
      _rule.cueHitCount(transcripts);

  /// The LLM did not report trouble: the rule classifier gets the last word.
  /// A cue hit makes the cycle detected with [sourceRuleComplement]; a miss
  /// keeps the LLM's "not trouble" ([llmVerdict] says how it got there).
  Classification _complement(
      String transcript, int llmLatencyMs, String llmVerdict) {
    final cue = _rule.matchedCue(transcript);
    if (cue != null) {
      return Classification(
        trouble: true,
        source: sourceRuleComplement,
        latencyMs: llmLatencyMs,
        evidence: cue,
        llmVerdict: llmVerdict,
        ruleVerdict: 'hit',
      );
    }
    return Classification(
      trouble: false,
      source: sourceLlm,
      latencyMs: llmLatencyMs,
      llmVerdict: llmVerdict,
      ruleVerdict: 'miss',
    );
  }

  Classification _runRule(String transcript, String reason,
      {String? llmVerdict}) {
    final start = DateTime.now();
    // The cue itself, not just the bool: a fallback false positive must be
    // reviewable on the same footing as an LLM one, without
    // re-deriving the cue offline.
    final cue = _rule.matchedCue(transcript);
    final latency = DateTime.now().difference(start).inMilliseconds;
    return Classification(
      trouble: cue != null,
      source: sourceRuleFallback,
      latencyMs: latency,
      evidence: cue,
      reason: reason,
      llmVerdict: llmVerdict,
      ruleVerdict: cue != null ? 'hit' : 'miss',
    );
  }
}

/// Marker thrown by the LLM-classify callback when the model's output
/// carries no recognisable verdict token — the dispatcher treats it the same
/// as a timeout (run the rule classifier), recorded with
/// `reason: "llm_unparseable"` so the two stay distinguishable.
class _LlmUnparseable implements Exception {
  const _LlmUnparseable();
}

/// Helper for plug-in LLM call implementations: parse the raw response
/// to a bool, throwing [_LlmUnparseable] on failure. Default
/// implementations bind to this so the dispatcher's fallback rule is
/// consistent across LLM backends.
({bool trouble, bool ok}) tryParseTrouble(String rawLlmResponse) {
  final parsed = parseLlmResponse(rawLlmResponse);
  if (parsed.unparseable) return (trouble: false, ok: false);
  return (trouble: parsed.trouble, ok: true);
}

/// Convenience for binding `LlmClassifyCall` to a raw text-emitting LLM
/// (the common shape of flutter_gemma, openai-style APIs, etc.).
LlmClassifyCall buildLlmClassifyCall(
  Future<String> Function(String prompt) callLlm,
) {
  return (transcript) async {
    final start = DateTime.now();
    final raw = await callLlm(transcript);
    final latency = DateTime.now().difference(start).inMilliseconds;
    final parsed = parseLlmResponse(raw);
    if (parsed.unparseable) {
      throw const _LlmUnparseable();
    }
    return (
      trouble: parsed.trouble,
      latencyMs: latency,
      evidence: parsed.evidence,
    );
  };
}
