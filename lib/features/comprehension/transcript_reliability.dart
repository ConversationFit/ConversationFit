/// Reliability signals for a speech-to-text transcript, and the sanitisation
/// applied before a transcript is judged.
///
/// The premise: some transcripts are not wrong about WHAT was said, they are
/// evidence that the decoder had nothing to work with. Judging those lets
/// the classifier fire on windows whose quoted phrase carries no
/// comprehension-trouble cue at all.
library;

/// Non-speech annotation spans emitted by whisper models on noise: bracketed
/// (`[Musik]`), parenthesised (`(Applaus)`) or asterisked (`* Stimmengewirr *`)
/// sound events. These are the model describing the audio, never the speaker
/// signalling anything, so they must not be classifiable or quotable.
final RegExp _annotationSpan = RegExp(r'\[[^\]]*\]|\([^)]*\)|\*[^*]*\*');

/// Separators for the REPETITION check only, deliberately finer than a
/// sentence terminator. A decoder stuck in a loop does not reliably punctuate
/// what it repeats: `wie bitte, wie bitte, wie bitte` and the same line
/// emitted twice with only a newline between are the same failure as
/// `Ich habe nichts gehört. Ich habe nichts gehört.`, and a terminator-only
/// split walked straight past both. (A short QUESTION doubled and
/// question-terminated, e.g. `Hä? Hä?`, is a different shape entirely, see
/// [maxInterrogativeDoubletTokens].)
///
/// Not shared with the interrogative cue matching in `rule_classifier.dart`,
/// which splits on terminators only and must keep doing so: a comma is not a
/// clause boundary for "the whole clause must BE the cue".
final RegExp _repetitionSplit = RegExp(r'[.!?…,;:\n\r]+');
final RegExp _nonMatchChar = RegExp(r'[^a-zäöüß0-9]');
final RegExp _whitespaceRun = RegExp(r'\s+');

/// Minimum normalised length for a clause to count in a repetition
/// comparison. **2**, the same floor and the same reason as
/// `minEvidenceChars`: `hä` normalises to two characters and is the canonical
/// "I didn't catch that", so a floor above it would blind this check to the
/// very phrase the system exists to detect. It only excludes a stray single
/// character repeating.
const int minRepeatedClauseChars = 2;

/// Longest token pattern [hasUnpunctuatedRepetitionLoop] will treat as a
/// repeating unit. **4**, and this is a safety property rather than a
/// performance one.
///
/// Longer patterns can represent clause cycles or repeated speech. Capping
/// this token-level rule limits false positives; whole-sentence cycles are
/// handled by [hasPeriodicRepetitionLoop].
const int maxRepeatedTokenPatternTokens = 4;

/// Consecutive verbatim repeats a token pattern needs before it can count as
/// a loop. **4**.
///
/// Three consecutive repeats of one token can be ordinary emphasis
/// ("nein, nein, nein"); a higher threshold reduces false positives.
const int minConsecutiveTokenRepeats = 4;

/// Share of a window's tokens the repeats must cover, in percent. **60**.
///
/// Coverage distinguishes a pattern dominating the window from a phrase
/// repeated for emphasis within otherwise varied speech.
const int minTokenRepeatCoveragePercent = 60;

/// Case-folded, punctuation-free, whitespace-collapsed form used whenever two
/// pieces of transcript text are compared for equality or containment.
///
/// Shared with the evidence check so a quote and a clause are never compared
/// under two different notions of "the same text".
String normalizeForMatching(String s) => normalizeWithSourceIndex(s).text;

/// [normalizeForMatching] plus, for every character of the result, the index
/// in [s] that produced it.
///
/// The map is what lets the evidence check anchor a quote back to the
/// transcript it came from: matching happens on the normalised text, but the
/// cue matcher needs the ORIGINAL text at that position, because the
/// punctuation an interrogative cue matches on is exactly what normalisation
/// removes. One implementation, so the two forms can never disagree about
/// what a character is.
({String text, List<int> sourceIndex}) normalizeWithSourceIndex(String s) {
  final text = StringBuffer();
  final sourceIndex = <int>[];
  var pendingSeparator = false;
  for (var i = 0; i < s.length; i++) {
    final lowered = s[i].toLowerCase();
    if (lowered.length != 1 || _nonMatchChar.hasMatch(lowered)) {
      pendingSeparator = true;
      continue;
    }
    // A separator run collapses to one space, and a run before the first kept
    // character to nothing: the trim and the whitespace collapse of the plain
    // form, done in one pass.
    if (pendingSeparator && sourceIndex.isNotEmpty) {
      text.write(' ');
      sourceIndex.add(i);
    }
    pendingSeparator = false;
    text.write(lowered);
    sourceIndex.add(i);
  }
  return (text: text.toString(), sourceIndex: sourceIndex);
}

/// [transcript] with non-speech annotation spans removed and the whitespace
/// they leave behind collapsed.
///
/// Applied to the copy handed to the classifier and to evidence verification
/// only. The persisted transcript is never rewritten: a stored bundle has to
/// keep showing what STT actually produced.
String stripNonSpeechAnnotations(String transcript) => transcript
    .replaceAll(_annotationSpan, ' ')
    .replaceAll(_whitespaceRun, ' ')
    .trim();

/// Longest normalised clause, in tokens, [hasRepetitionLoop] will exempt from
/// the loop verdict when it repeats EXACTLY twice and both repeats are
/// question-terminated in the raw transcript. **2**.
///
/// A listener's short question said twice, "Was? Was?", "Hä? Hä?", "Wie bitte?
/// Wie bitte?", is the repair signal this app exists to detect, not a decoder
/// failure. The exemption is narrow: a run of three or more repeats and a
/// non-question doublet ("Ja. Ja.") remain subject to the loop rule.
const int maxInterrogativeDoubletTokens = 2;

/// [transcript] split on [_repetitionSplit], normalised under
/// [normalizeForMatching], and paired with the raw separator text that
/// immediately follows each piece (`''` for a trailing piece with no
/// terminator, e.g. the tail after the transcript's own last punctuation
/// mark). A piece whose normalised length falls below
/// [minRepeatedClauseChars] is dropped, exactly as the plain split-and-filter
/// this replaces did: a stray empty piece from leading/trailing punctuation
/// must not participate in a repetition comparison.
///
/// The terminator is what lets [hasRepetitionLoop] tell a question-doubled
/// repair apart from a decoder loop: the two shapes can differ only in
/// whether the transcript put a `?` after each repeat, and
/// [normalizeForMatching] throws that exact character away, so the raw
/// terminator has to be carried alongside the normalised text rather than
/// recovered from it.
List<({String text, String terminator})> _clausesWithTerminators(
  String transcript,
) {
  final pieces = <({String text, String terminator})>[];
  var start = 0;
  for (final m in _repetitionSplit.allMatches(transcript)) {
    final text = normalizeForMatching(transcript.substring(start, m.start));
    if (text.length >= minRepeatedClauseChars) {
      pieces.add((text: text, terminator: m.group(0)!));
    }
    start = m.end;
  }
  final tail = normalizeForMatching(transcript.substring(start));
  if (tail.length >= minRepeatedClauseChars) {
    pieces.add((text: tail, terminator: ''));
  }
  return pieces;
}

/// Whether [transcript] repeats the same clause back to back.
///
/// Adjacency is the signature. A phrase recurring later in a window is
/// ordinary speech; a phrase repeated with nothing between it is what the
/// decoder emits when the audio carries no information. Clauses are split on
/// [_repetitionSplit] and compared under [normalizeForMatching], so the
/// repeat is caught across differences in case and punctuation.
///
/// Splitting on commas and newlines as well as terminators costs the odd
/// ordinary utterance ("Nein, nein, das stimmt nicht"): that cycle is
/// suppressed rather than judged. The trade is deliberate and one-sided, the
/// same one the whole gate makes. A loop with no separators at all stays out
/// of reach of THIS check and is caught by
/// [hasUnpunctuatedRepetitionLoop] instead.
///
/// This is a reliability signal, not a trouble cue. It compares neighbours
/// only; [hasPeriodicRepetitionLoop] handles longer clause cycles.
///
/// Gate call sites use [hasAnyRepetitionLoop] to include undelimited loops;
/// this function stays public so verdicts can be attributed to either rule.
///
/// INTERROGATIVE DOUBLET EXEMPTION: an adjacent-equal run is
/// NOT a loop when all three hold: the run repeats EXACTLY twice, the
/// normalised clause has at most [maxInterrogativeDoubletTokens] tokens, and
/// BOTH occurrences are terminated by a separator run containing `?` in the
/// raw transcript. A run of three or more repeats, a longer clause, or a
/// non-question terminator is still a loop, exactly as before. The exemption
/// stays structural rather than content-aware (this check still has no
/// access to cue content); see [maxInterrogativeDoubletTokens].
bool hasRepetitionLoop(String transcript) {
  final clauses = _clausesWithTerminators(transcript);
  var i = 1;
  while (i < clauses.length) {
    if (clauses[i].text != clauses[i - 1].text) {
      i++;
      continue;
    }
    // An adjacent-equal run starts at i-1. Its full length has to be known
    // before deciding anything: the doublet exemption applies only to a run
    // of EXACTLY two, so a third repeat anywhere in the run rules it out.
    final runStart = i - 1;
    var runEnd = i;
    while (runEnd + 1 < clauses.length &&
        clauses[runEnd + 1].text == clauses[runStart].text) {
      runEnd++;
    }
    final tokenCount =
        clauses[runStart].text.split(' ').where((t) => t.isNotEmpty).length;
    final isInterrogativeDoublet = runEnd == runStart + 1 &&
        tokenCount <= maxInterrogativeDoubletTokens &&
        clauses[runStart].terminator.contains('?') &&
        clauses[runEnd].terminator.contains('?');
    if (!isInterrogativeDoublet) return true;
    // Exempted: skip past the whole run and keep scanning. A loop elsewhere
    // in the same window must still be caught.
    i = runEnd + 1;
  }
  return false;
}

/// Whether [transcript] is essentially one short token pattern repeated, with
/// no punctuation needed to mark where one repeat ends and the next begins.
///
/// The failure [hasRepetitionLoop] cannot see. That check reads only what the
/// decoder delimited, and a whisper model stuck on low-information audio
/// often emits the same handful of tokens over and over with no separator at
/// all.
///
/// Tokens are the pieces of [normalizeForMatching], so case, punctuation and
/// whitespace are already gone and this rule sees the same character set the
/// cue matcher does. A window is a loop when SOME run of a pattern of 1 to
/// [maxRepeatedTokenPatternTokens] tokens satisfies BOTH conditions:
///
/// * it repeats consecutively at least [minConsecutiveTokenRepeats] times, and
/// * those repeats cover at least [minTokenRepeatCoveragePercent] percent of
///   the window's tokens.
///
/// Both conditions matter. Repeat count alone can fire on a genuine cue
/// phrase repeated for emphasis inside varied
/// speech scores high on it. Coverage alone would fire on a two-token window
/// holding one word twice. Together they say "this window is essentially one
/// pattern, repeated more times than emphasis explains", which is the most a
/// gate with no access to cue content can safely call a decoder failure.
///
/// The repeated unit carries the same [minRepeatedClauseChars] floor as a
/// repeated clause, counted over its letters and digits, so a stray single
/// character repeating is not a loop while `hä` still is. At two tokens and
/// up the floor is cleared by construction, which is intended: two positions
/// alternating is a pattern, not a stray character.
///
/// Like [hasRepetitionLoop] this is a reliability signal only, never a cue.
bool hasUnpunctuatedRepetitionLoop(String transcript) {
  final tokens = normalizeForMatching(transcript)
      .split(' ')
      .where((t) => t.isNotEmpty)
      .toList(growable: false);
  final total = tokens.length;
  for (var n = 1; n <= maxRepeatedTokenPatternTokens; n++) {
    // Below this length the window cannot hold the required repeats at all,
    // and n only grows from here.
    if (n * minConsecutiveTokenRepeats > total) break;
    var i = 0;
    while (i + n <= total) {
      var repeats = 1;
      while (i + n * (repeats + 1) <= total &&
          _patternRepeatsAt(tokens, i, i + n * repeats, n)) {
        repeats++;
      }
      if (repeats >= minConsecutiveTokenRepeats &&
          repeats * n * 100 >= minTokenRepeatCoveragePercent * total &&
          tokens.sublist(i, i + n).join().length >= minRepeatedClauseChars) {
        return true;
      }
      // A run starting inside a maximal run is a rotation of the same
      // pattern: it can never repeat more times or cover more tokens, and its
      // letters are the same multiset, so it cannot clear the floor either.
      // Skipping past it keeps this linear on the degenerate window that is
      // one token repeated hundreds of times.
      i += repeats > 1 ? n * repeats : 1;
    }
  }
  return false;
}

bool _patternRepeatsAt(List<String> tokens, int from, int at, int length) {
  for (var k = 0; k < length; k++) {
    if (tokens[at + k] != tokens[from + k]) return false;
  }
  return true;
}

/// Sentence terminators for [hasPeriodicRepetitionLoop]: the rule counts
/// whole SENTENCES, so a comma inside one does not split it.
final RegExp _sentenceSplit = RegExp(r'[.!?…]+');

/// Fewest tokens a sentence needs before its recurrence can count as a loop.
/// **3**. One- and two-token sentences recur in ordinary speech ("Ja. Gut.
/// Ja. Klar. Ja.", "Wie bitte?" asked again later), and a short repair
/// question said repeatedly is the very signal this app detects.
const int minPeriodicSentenceTokens = 3;

/// How often a sentence of at least [minPeriodicSentenceTokens] tokens must
/// occur in one window, adjacent or not, before it is a loop. **6**.
///
/// The threshold allows shorter recurrences while detecting a sentence that
/// repeats extensively within the window.
const int minPeriodicSentenceRepeats = 6;

/// How many times in a row two different clauses must alternate (A, B, A,
/// B, ...) before it is a loop. **4** pairs, eight clauses. Separate from
/// [minPeriodicSentenceRepeats] because an alternation is consecutive, so it
/// needs fewer repeats to identify a repeated pattern.
const int minPeriodicPairRepeats = 4;

/// Whether [transcript] repeats a whole sentence, or an alternating pair of
/// clauses, more often than speech does.
///
/// The hole this closes: a decoder loop whose unit is one sentence with an
/// internal comma. [hasRepetitionLoop] splits on the comma, so the pieces
/// run A, B, A, B and no two NEIGHBOURS are equal; the unit is also longer
/// than [maxRepeatedTokenPatternTokens], so [hasUnpunctuatedRepetitionLoop]
/// cannot reach it either. Two shapes, either is enough:
///
/// * a normalised sentence (split on sentence terminators only) of at least
///   [minPeriodicSentenceTokens] tokens that occurs at least
///   [minPeriodicSentenceRepeats] times anywhere in the window, adjacent or
///   not, and
/// * a pair of different clauses (split as [hasRepetitionLoop] splits)
///   alternating A, B, A, B, ..., at least [minPeriodicPairRepeats] times in
///   a row, the pair spanning at least [minPeriodicSentenceTokens] tokens. This
///   covers the same loop when the decoder dropped its sentence terminators.
///
/// The thresholds balance detecting long loops against rejecting repeated
/// speech. The interrogative doublet exemption remains in the adjacent rule.
///
/// A reliability signal only, like the other two rules. Never a cue.
bool hasPeriodicRepetitionLoop(String transcript) {
  final counts = <String, int>{};
  for (final raw in transcript.split(_sentenceSplit)) {
    final sentence = normalizeForMatching(raw);
    if (sentence.isEmpty) continue;
    if (sentence.split(' ').length < minPeriodicSentenceTokens) continue;
    final seen = (counts[sentence] ?? 0) + 1;
    if (seen >= minPeriodicSentenceRepeats) return true;
    counts[sentence] = seen;
  }
  final clauses = _clausesWithTerminators(transcript)
      .map((c) => c.text)
      .toList(growable: false);
  final span = 2 * minPeriodicPairRepeats;
  for (var i = 0; i + span <= clauses.length; i++) {
    final a = clauses[i];
    final b = clauses[i + 1];
    if (a == b) continue;
    if ('$a $b'.split(' ').length < minPeriodicSentenceTokens) continue;
    var ok = true;
    for (var k = 2; k < span && ok; k += 2) {
      ok = clauses[i + k] == a && clauses[i + k + 1] == b;
    }
    if (ok) return true;
  }
  return false;
}

/// Whether [transcript] carries a repetition failure signature of any shape:
/// a delimited clause repeated back to back ([hasRepetitionLoop]), an
/// undelimited token pattern filling the window
/// ([hasUnpunctuatedRepetitionLoop]), or a sentence or clause pair recurring
/// through the window ([hasPeriodicRepetitionLoop]).
///
/// The predicate every gate call site uses. The two rules answer different
/// questions and have their own thresholds for their own reasons, so they stay
/// separate functions; this one exists so a call site cannot reach half the
/// gate by picking the more familiar-looking name.
bool hasAnyRepetitionLoop(String transcript) =>
    hasRepetitionLoop(transcript) ||
    hasUnpunctuatedRepetitionLoop(transcript) ||
    hasPeriodicRepetitionLoop(transcript);

/// Ceiling on words per second of DETECTED SPEECH a transcript may claim
/// before it is treated as a decode failure rather than a transcript of real
/// speech. **20**.
///
/// Word rate can catch implausible output that structural repetition rules
/// miss. The threshold leaves margin for speech the live speech gate may
/// undercount; it cannot guarantee that valid speech is never rejected.
const int maxWordsPerSpeechSecond = 20;

/// Whether [transcript]'s word count is implausible for [detectedSpeech]:
/// more words than a human could plausibly have produced in that much
/// detected speech, which is a decoder emitting more text than the audio
/// supports rather than a transcript of real speech.
///
/// [detectedSpeech] is the live speech gate's own measurement for this cycle
/// (`DetectionEngine._detectedSpeech`), reused here rather than re-measured,
/// one measurement, one meaning. Null or non-positive means no measurement
/// was available (the gate disabled, or its detector failed), and this check
/// FAILS OPEN in that case: the same convention the speech gate itself uses,
/// so a cycle this check cannot measure is never blocked by it.
///
/// [transcript] is assumed already sanitised of non-speech annotation, the
/// same assumption [hasRepetitionLoop] and [hasUnpunctuatedRepetitionLoop]
/// make: the caller passes the [stripNonSpeechAnnotations] copy, and this
/// function does NOT call it again defensively. That cost is paid once per
/// cycle by the caller, not once per rule in this file.
///
/// Tokens are the space-separated pieces of [normalizeForMatching], the same
/// tokenisation [hasUnpunctuatedRepetitionLoop] uses. The comparison,
/// `tokens * 1000 > maxWordsPerSpeechSecond * detectedSpeech.inMilliseconds`,
/// is integer arithmetic throughout, so no duration is ever divided down to
/// a words-per-second value that could round the wrong way at a boundary.
///
/// A reliability signal only, exactly like [hasAnyRepetitionLoop]. Never a
/// trouble cue: an implausible word count says the decoder failed, not that
/// the speaker asked something.
bool hasImplausibleWordRate(String transcript, Duration? detectedSpeech) {
  if (detectedSpeech == null || detectedSpeech <= Duration.zero) return false;
  final tokens = normalizeForMatching(transcript)
      .split(' ')
      .where((t) => t.isNotEmpty)
      .length;
  return tokens * 1000 >
      maxWordsPerSpeechSecond * detectedSpeech.inMilliseconds;
}

/// Whether [transcript] fails the reliability gate's three checks
/// (annotation-only, any repetition loop, an implausible word count for
/// [detectedSpeech]). The dispatcher runs the same checks ahead of the
/// classifier; a caller that transcribes without classifying (the gated last
/// cycle of a recorded test session) asks here instead, so a decoder failure
/// is judged identically on both paths.
bool isUnreliableTranscript(String transcript, {Duration? detectedSpeech}) {
  final stripped = stripNonSpeechAnnotations(transcript);
  final annotationOnly = stripped.isEmpty && transcript.trim().isNotEmpty;
  return annotationOnly ||
      hasAnyRepetitionLoop(stripped) ||
      hasImplausibleWordRate(stripped, detectedSpeech);
}
