/// Verification of the phrase an LLM quotes to justify a TROUBLE verdict.
///
/// The classifier over-triggered on live speech (`source: llm`, inside the
/// timeout), returning TROUBLE for windows that held no genuine trouble phrase.
/// Rewording the prompt is a *request* the model can ignore, and there is no
/// way to tell that it did. So the mechanism is not the wording, it is this
/// check: the model must name the phrase it reacted to, and that phrase must
/// actually occur in the transcript. An invented justification cannot produce
/// an NUI.
library;

import 'rule_classifier.dart';
import 'transcript_reliability.dart';

/// Minimum length of a normalised quote for it to count as evidence.
///
/// **2**, set by the shortest genuine cue in the domain: `hä?` normalises to
/// `hä`. That is the canonical German "I didn't catch that" and it is the
/// first entry in [defaultTroubleCues]. A floor that excluded it would
/// discard the very signal this system exists to detect.
///
/// This is a guard against a stray single character, NOT a quality bar. The
/// quality comes from the existence check in [verifiedEvidence]: a short quote
/// still has to be one the model chose AND one that occurs in the transcript.
const int minEvidenceChars = 2;

/// The verified evidence for a TROUBLE verdict, or null when [quote] does not
/// support one.
///
/// Three conditions, all of which fail the same safe way:
///
/// 1. **Length.** The normalised quote meets [minEvidenceChars].
/// 2. **Existence.** The quote occurs in [transcript] as whole words.
/// 3. **Meaning.** The transcript CLAUSE enclosing one of those occurrences
///    carries a comprehension-trouble cue.
///
/// Condition 3 closes the gap existence leaves open. Existence constrains
/// the model's honesty about copying, not its judgement about meaning: with a
/// garbled transcript there is always SOME real phrase to quote, and the model
/// can quote one that signals nothing. Cue
/// matching reuses [RuleClassifier] rather than a second lexicon, so the two
/// classifiers compose: the rule path asks whether a cue is present, the LLM
/// asks whether it is a real breakdown in context, and TROUBLE needs both.
///
/// The cue is judged on the TRANSCRIPT, never on the model's re-typed quote,
/// because the two are not the same text and reading the cue off the quote is
/// wrong in both directions. A model that types `Was?` for a `was` buried
/// inside `etwas` would hand itself an interrogative that was never asked; a
/// model that drops the `?` off a genuine `Was?` would lose one that was.
/// [_anchoredOccurrences] resolves the quote to the transcript positions it
/// actually matches and hands the enclosing CLAUSE of each, punctuation
/// intact, to the cue matcher.
///
/// The clause, not the quote's own extent, is what makes the two paths
/// compose. Judging the extent the model typed let it synthesise a cue the
/// window did not contain (`was` inside "Machst du auch so was?" arriving as
/// `was?`), so the LLM path could accept evidence where [RuleClassifier] on
/// the whole window found nothing. A clause of the transcript is a clause the
/// rule path also sees, so acceptance here now implies acceptance there.
///
/// Both sides are compared after [stripNonSpeechAnnotations], so a sound-event
/// token the STT model emitted can be neither quoted nor matched.
///
/// Returns the **original** [quote], not the normalised or sanitised form, so
/// what gets persisted and shown reads the way the model wrote it. Every null
/// resolves to a CLEAR verdict upstream.
String? verifiedEvidence(
  String quote,
  String transcript, {
  RuleClassifier? cues,
}) {
  final normalizedQuote =
      normalizeForMatching(stripNonSpeechAnnotations(quote));
  if (normalizedQuote.length < minEvidenceChars) return null;

  final sanitizedTranscript = stripNonSpeechAnnotations(transcript);
  final normalizedTranscript = normalizeWithSourceIndex(sanitizedTranscript);
  if (normalizedTranscript.text.isEmpty) return null;
  if (!normalizedTranscript.text.contains(normalizedQuote)) return null;

  final matcher = cues ?? RuleClassifier();
  for (final anchored in _anchoredOccurrences(
    normalizedQuote,
    normalizedTranscript,
    sanitizedTranscript,
  )) {
    final cue = matcher.matchedCue(
      anchored.clause,
      followingText: anchored.following,
    );
    if (cue != null) return quote;
  }
  return null;
}

/// The enclosing CLAUSE of the transcript at every whole-word occurrence of
/// [normalizedQuote].
///
/// Two rules, and both of them are the point of anchoring:
///
/// * **Whole words only.** The normalised form holds word characters and
///   single spaces, so a space or a string edge IS the word boundary. Without
///   this, `was` matches inside `etwas` and an ordinary sentence becomes an
///   interrogative.
/// * **The clause is the transcript's, not the quote's.** An occurrence
///   expands in both directions to the clause containing it, so what reaches
///   the cue matcher is text whose boundaries the TRANSCRIPT chose. Extending
///   only forward, to punctuation the quote had not earned, let a quote
///   NARROWER than its clause pass itself off as a whole one: `was` quoted
///   from "Machst du auch so was?" became `was?` and collected the
///   interrogative cue that nobody had asked.
///
/// An occurrence spanning several clauses yields all of them as one span, and
/// [RuleClassifier.matchedCue] then splits it on the same terminators, so any
/// one clause carrying a cue is enough.
///
/// Each span comes with the transcript text after it, `following`, which the
/// cue matcher reads ONLY for its split-question guard: a quoted "Was?"
/// must be judged with the clause that follows it in the window, or the LLM
/// path would accept a split question the rule path rejects.
Iterable<({String clause, String following})> _anchoredOccurrences(
  String normalizedQuote,
  ({String text, List<int> sourceIndex}) normalizedTranscript,
  String sanitizedTranscript,
) sync* {
  final text = normalizedTranscript.text;
  for (var at = text.indexOf(normalizedQuote);
      at >= 0;
      at = text.indexOf(normalizedQuote, at + 1)) {
    final end = at + normalizedQuote.length;
    if (at > 0 && text[at - 1] != ' ') continue;
    if (end < text.length && text[end] != ' ') continue;
    final start = normalizedTranscript.sourceIndex[at];
    final stop = normalizedTranscript.sourceIndex[end - 1] + 1;
    final clauseEnd = _clauseEnd(sanitizedTranscript, stop);
    yield (
      clause: sanitizedTranscript.substring(
        _clauseStart(sanitizedTranscript, start),
        clauseEnd,
      ),
      following: sanitizedTranscript.substring(clauseEnd),
    );
  }
}

/// Where the clause containing [from] begins: just after the nearest preceding
/// terminator, or the start of [source] when there is none.
int _clauseStart(String source, int from) {
  for (var i = from - 1; i >= 0; i--) {
    if (clauseTerminators.contains(source[i])) return i + 1;
  }
  return 0;
}

/// Where the clause containing [from] ends: past the terminator run that
/// closes it, or the end of [source] when the clause is never terminated.
///
/// An unterminated tail is one clause, which is the honest reading of a
/// transcript that never ends a sentence. An interrogative cue then has to
/// equal that whole span and will not, while a phrase cue would have matched
/// the window anyway.
int _clauseEnd(String source, int from) {
  for (var i = from; i < source.length; i++) {
    if (!clauseTerminators.contains(source[i])) continue;
    var end = i + 1;
    while (end < source.length && clauseTerminators.contains(source[end])) {
      end++;
    }
    return end;
  }
  return source.length;
}
