import 'transcript_reliability.dart';

/// Default trouble cues: short German phrases or standalone-clause forms
/// that almost always indicate the speaker did not understand. Used by the
/// rule classifier as a deterministic, near-zero-latency fallback when the
/// LLM stalls.
///
/// A phrase cue matches as a
/// word-bounded, case- and punctuation-tolerant substring. A cue written with
/// a trailing `?` is an INTERROGATIVE cue and matches only as a complete
/// QUESTION clause, so
/// `'was?'` matches a bare "Was?" asked back, but neither the ordinary "was"
/// of "was ich meine" nor the tail of a longer question that merely ends in
/// that word. A cue written with a trailing `.` is a STANDALONE-CLAUSE cue
/// and matches only when it IS a complete clause bounded by any of
/// [clauseTerminators], not only `?`. This applies the same whole-clause rule
/// to a cue that is not itself a question.
///
/// Standalone `'was'` is excluded: it is
/// an everyday conversational word, not a trouble signal, and can match
/// ordinary speech. The interrogative `'was?'` takes its place: it
/// carries the trouble signal a bare "was" does not. The phrase cues and the
/// whisper-artifact cues (`'haie'`, `'wieder holen'`) all carry a real trouble
/// signal and stay.
///
/// `'sorry.'` uses the standalone-clause form because the word can also be
/// an ordinary mid-clause hedge. The
/// standalone-clause form matches only a bare "Sorry."/"Sorry?".
///
/// `'verstehe das nicht'` and `'verstehe es nicht'`:
/// they cover present-tense first-person expressions that the past-participle
/// `'nicht verstanden'` does not cover under either word order.
///
/// A third, bare `'verstehe nicht'` form (no direct-object pronoun) was
/// excluded: it can match ordinary non-trouble speech, because
/// "verstehe" and "nicht" with nothing but an ordinary relative clause
/// between them ("ich verstehe nicht, was/dass ...") is common outside of a
/// first-person comprehension signal in a way the two direct-object forms
/// are not.
///
/// `'bitte was?'` is an interrogative, not a substring:
/// a standalone "excuse me, what?" that `'wie bitte'` does not cover. Kept
/// as a whole-question-clause cue because the unconstrained substring "bitte
/// was" also occurs inside ordinary sentences that use the two words for
/// unrelated reasons.
///
/// Two candidate additions are excluded:
/// a second-/third-person "you don't understand"
/// phrasing (not a signal about the SPEAKER's own comprehension), and a
/// generic "how does that work again?" clarification phrasing (too common in
/// ordinary content questions unrelated to catching spoken words).
///
/// Clarification cues capture a speaker asking back for the meaning or a
/// repeat of what was said. The bare questions are whole-clause
/// interrogatives, so the same words inside a longer content question ("Wie war
/// das Wetter?") do not fire. Two short replies are standalone clauses, and the
/// explicit first-person statements are phrase cues.
///
/// A bare `'wie?'` is excluded: "Wie?" is the
/// ordinary "how?" asking for details as well as "pardon?". The
/// colloquial and decoder variants of "was meinst du?" are included.
///
/// The PREFIX-QUESTION kind: a cue
/// written `<prefix> ...?` matches a question clause that STARTS with the
/// prefix as whole words and has at most [maxPrefixQuestionTokens] tokens.
/// A confirmation check ("Du meinst die Übersetzung?") repeats back what the
/// speaker thinks they heard, so its tail is open, and only its opening and
/// its brevity carry the signal.
const List<String> defaultTroubleCues = [
  'hä',
  'haie', // Whisper-tiny mistranscription of "hä"
  'wie bitte',
  'was hast du gesagt',
  'was hast du',
  'was?', // interrogative "what?" asked back, replaces the removed bare 'was'
  'bitte was?', // interrogative "excuse me, what?"
  'sorry.', // standalone-clause hedge only
  'kannst du das wiederholen',
  'kannst du das bitte wiederholen',
  'wiederholen',
  'wieder holen', // Whisper-tiny compound-split of "wiederholen"
  'nicht verstanden',
  'verstehe das nicht', // present-tense first person
  'verstehe es nicht', // present-tense first person
  'konnte nichts hören',
  // Clarification questions.
  'was meinst du?',
  'was meinste?', // colloquial contraction
  'was meinst?', // pronoun dropped
  "was meint's?", // colloquial contraction
  'was meint?', // base STT drops the second person ending
  'wie meinst du das?',
  'was meinst du damit?',
  'wie meinst du?',
  'wie jetzt?',
  'was war das?',
  'wie war das?',
  'bitte?',
  'nochmal?',
  'noch mal?',
  'was nochmal?',
  'zu leise.',
  'nochmal bitte.',
  'nicht mitbekommen',
  'versteh dich nicht',
  'verstehe dich nicht',
  'hab dich nicht verstanden',
  'habe dich nicht verstanden',
  'akustisch nicht verstanden',
  'kannst du das nochmal sagen',
  'sag das nochmal',
  'nochmal sagen',
  // Confirmation checks, prefix-question kind.
  'du meinst ...?',
  'meinst du ...?',
  'also du meinst ...?',
];

/// Marker that turns an interrogative cue into a PREFIX-QUESTION cue: the
/// cue text before it is a prefix a question clause must start with.
const String prefixQuestionMarker = '...?';

/// Longest question clause, in tokens, a prefix-question cue matches.
/// **8**: a confirmation check names back one short thing ("Du meinst den
/// Zug um acht?"); a longer question that happens to open with the same
/// words is a content question about something else.
const int maxPrefixQuestionTokens = 8;

/// Sentence terminators, the one definition of where a clause ends.
///
/// Shared with the evidence check, which resolves a quote to
/// the clause enclosing it and must cut that clause exactly where
/// [RuleClassifier] does. Two copies of these four characters agreed only by
/// inspection, and the whole point of the interrogative rule is that both
/// paths mean the same thing by "a complete clause".
///
/// Deliberately NOT the repetition check's split in
/// `transcript_reliability.dart`, which also breaks on commas, semicolons,
/// colons and line breaks. A comma is not a clause boundary here.
const String clauseTerminators = '.!?…';

/// Deterministic, network-free, model-free classifier. Returns true iff the
/// transcript contains any configured cue: a phrase cue as a word-bounded
/// substring, an interrogative cue as a complete clause.
///
/// Back-to-back repetition is a reliability signal handled before
/// classification (`transcript_reliability.dart`), not a verdict.
class RuleClassifier {
  final List<String> cues;

  RuleClassifier({List<String>? cues}) : cues = cues ?? defaultTroubleCues {
    for (final cue in this.cues) {
      if (cue.contains('...') &&
          !cue.trimRight().endsWith(prefixQuestionMarker)) {
        throw ArgumentError.value(
          cue,
          'cues',
          'a prefix-question cue must end with "$prefixQuestionMarker"',
        );
      }
    }
  }

  bool classify(String transcript) => matchedCue(transcript) != null;

  /// The cue that fired, or null when nothing matched: the reviewable form of
  /// [classify].
  ///
  /// A fallback verdict must be able to say WHICH cue produced it, on the same
  /// footing as an LLM verdict quoting its phrase; an offline analysis had to
  /// re-derive this for every stored bundle because nothing recorded it.
  /// Evidence here means "what the decision rested on", which for the rule path
  /// is a cue rather than a transcript quote.
  ///
  /// [followingText] is the transcript text right after [transcript], used
  /// ONLY by the split-question guard (see [_isSplitQuestion]) to see the
  /// clause that follows the last one here. The evidence check hands in one
  /// clause at a time and passes the rest of the window here, so the guard
  /// judges a quoted "Was?" exactly as it judges it in the whole window. It
  /// never supplies a cue of its own.
  String? matchedCue(String transcript, {String followingText = ''}) {
    final normalized = _normalize(transcript);
    List<_Clause>? clauses;
    for (final cue in cues) {
      final normalizedCue = _normalize(cue);
      if (normalizedCue.isEmpty) continue;
      final trimmedCue = cue.trimRight();
      if (trimmedCue.endsWith(prefixQuestionMarker)) {
        // Prefix-question cue: a question clause that STARTS with the prefix as whole
        // words and stays within maxPrefixQuestionTokens.
        final prefix = normalizeForMatching(trimmedCue.substring(
          0,
          trimmedCue.length - prefixQuestionMarker.length,
        ));
        if (prefix.isEmpty) continue;
        clauses ??= _clauseSequence(transcript);
        for (final c in clauses) {
          if (c.terminator != '?') continue;
          for (final form in c.forms) {
            if (form != prefix && !form.startsWith('$prefix ')) continue;
            if (form.split(' ').length <= maxPrefixQuestionTokens) return cue;
          }
        }
        continue;
      }
      if (trimmedCue.endsWith('?')) {
        // Interrogative cue: the whole QUESTION clause must BE the cue.
        // Matching it as a
        // substring made every question whose last word is the cue word a
        // trouble signal.
        final bare = normalizeForMatching(cue);
        clauses ??= _clauseSequence(transcript);
        for (var i = 0; i < clauses.length; i++) {
          final c = clauses[i];
          if (c.terminator != '?') continue;
          // A lead-in is tolerated for multi-word cues only: a
          // bare one-word cue behind an interjection is a different
          // utterance ("Na, was?" is "so what?", pinned as not trouble).
          final hit = c.text == bare ||
              (bare.contains(' ') && c.leadStripped == bare);
          if (!hit) continue;
          if (_isSplitQuestion(bare, clauses, i, followingText)) continue;
          return cue;
        }
        continue;
      }
      if (trimmedCue.endsWith('.')) {
        // Standalone-clause cue:
        // the same "whole clause, not a fragment" rule as an interrogative,
        // generalized to a cue that is not itself a question. An all-purpose
        // hedge word like "sorry" is real trouble vocabulary in general but
        // not when it is one word inside a larger, unrelated clause.
        final bare = normalizeForMatching(cue);
        clauses ??= _clauseSequence(transcript);
        if (clauses.any((c) => c.terminator.isNotEmpty && c.text == bare)) {
          return cue;
        }
        continue;
      }
      if (_containsCue(normalized, normalizedCue)) return cue;
    }
    return null;
  }

  /// Number of distinct cue-bearing clauses across [transcripts]. Each
  /// transcript is cut after every
  /// terminator run and a clause counts when [matchedCue] fires on it, with
  /// the rest of its transcript as `followingText`, so it counts exactly
  /// where the rule path would fire. Clauses, not cues, because the lexicon
  /// nests; clauses that normalise alike count once, because a repeated
  /// clause is a whisper loop, not a second request.
  int cueHitCount(Iterable<String> transcripts) {
    final hits = <String>{};
    for (final raw in transcripts) {
      final text = stripNonSpeechAnnotations(raw);
      var start = 0;
      while (start < text.length) {
        var end = start;
        while (end < text.length && !clauseTerminators.contains(text[end])) {
          end++;
        }
        while (end < text.length && clauseTerminators.contains(text[end])) {
          end++;
        }
        final clause = text.substring(start, end);
        final following = text.substring(end);
        if (matchedCue(clause, followingText: following) != null) {
          hits.add(normalizeForMatching(clause));
        }
        start = end;
      }
    }
    return hits.length;
  }

  /// Whether the one-word question at [clauses]`[at]` is the head of a split
  /// question rather than a question asked back.
  ///
  /// Base STT sometimes cuts a bare "Was?" off the front of a longer question
  /// and then writes the question out in full ("Was? Was machst du
  /// morgen?"). The whole-clause rule alone reads that as a "what?" asked
  /// back. So a ONE-WORD interrogative cue does not fire when the clause
  /// immediately after it starts with the same word. A doubled "Was? Was?"
  /// still fires on its second clause, and a multi-word cue is never
  /// guarded: a cut that leaves two words behind is not the shape base STT
  /// produces.
  static bool _isSplitQuestion(
    String bare,
    List<_Clause> clauses,
    int at,
    String followingText,
  ) {
    if (bare.contains(' ')) return false;
    String? next;
    if (at + 1 < clauses.length) {
      next = clauses[at + 1].text;
    } else {
      final after = _clauseSequence(followingText);
      if (after.isNotEmpty) next = after.first.text;
    }
    if (next == null) return false;
    return next == bare || next.startsWith('$bare ');
  }

  /// The clauses of [transcript] in order, each normalised for comparison
  /// and paired with the terminator character that closed it (`''` for an
  /// unterminated tail). Empty clauses are dropped.
  ///
  /// A standalone-clause cue compares against the terminated clauses, an
  /// interrogative cue against the `?`-terminated ones, and the
  /// split-question guard looks at the clause after one, tail included. One
  /// routine for all of them, sharing clause terminators with `evidence.dart`.
  ///
  /// Splitting has to happen on the RAW text: [_normalize] collapses `.` and
  /// `,` to spaces, so by the time a cue is matched against it every clause
  /// boundary except `?` is already gone, which is exactly why the tail of a
  /// long question used to look like a bare one.
  static List<_Clause> _clauseSequence(String transcript) {
    final clauses = <_Clause>[];
    final buffer = StringBuffer();
    void flush(String terminator) {
      final raw = buffer.toString();
      buffer.clear();
      final clause = normalizeForMatching(raw);
      if (clause.isEmpty) return;
      clauses.add(_Clause(clause, terminator, _withoutLeadIn(raw)));
    }

    for (final rune in transcript.runes) {
      final char = String.fromCharCode(rune);
      if (clauseTerminators.contains(char)) {
        flush(char);
        continue;
      }
      buffer.write(char);
    }
    flush('');
    return clauses;
  }

  /// The normalised clause [raw] without its interjection lead-in, or null
  /// when it has none.
  ///
  /// Applied to multi-word interrogative cues and prefix-question cues only,
  /// never to a one-word cue: "Na, was?" is "so what?", not "pardon?".
  ///
  /// A lead-in is one or more comma-separated pieces of exactly one word
  /// each in front of the last piece: "Hä, was meinst du?", "Ja, was
  /// meint?". A one-word interjection does not change which question is
  /// asked. A longer piece ("Ich weiß nicht, was meinst du?") does: that is
  /// a sentence with its own content, often the "what do you think?" sense,
  /// and it keeps the whole-clause rule's protection.
  static String? _withoutLeadIn(String raw) {
    final pieces = raw.split(',');
    if (pieces.length < 2) return null;
    for (final lead in pieces.take(pieces.length - 1)) {
      final t = normalizeForMatching(lead);
      if (t.isEmpty || t.contains(' ')) return null;
    }
    final last = normalizeForMatching(pieces.last);
    return last.isEmpty ? null : last;
  }

  static String _normalize(String s) {
    return s.toLowerCase().replaceAll(RegExp(r'[^a-zäöüß0-9\?\s]'), ' ');
  }

  /// Word-boundary substring match. Avoids matching "was" inside "Wasser"
  /// while still matching "was?" or "was hast du gesagt".
  static bool _containsCue(String haystack, String needle) {
    final pattern = RegExp(
      '(?<![a-zäöüß0-9])${RegExp.escape(needle)}(?![a-zäöüß0-9])',
    );
    return pattern.hasMatch(haystack);
  }

}

/// One clause of a transcript as the cue matcher sees it: normalised [text],
/// the [terminator] that closed it (`''` for an unterminated tail), and
/// [leadStripped], the same clause without a one-word interjection lead-in
/// (null when it has none).
class _Clause {
  final String text;
  final String terminator;
  final String? leadStripped;

  const _Clause(this.text, this.terminator, this.leadStripped);

  /// The forms a whole-clause interrogative or prefix-question cue may
  /// equal. Standalone-clause cues compare [text] only.
  List<String> get forms =>
      leadStripped == null ? [text] : [text, leadStripped!];
}
