/// The two verdict tokens the classifier prompt asks for. Domain terms, not a
/// natural language's yes/no: they are language-neutral, they say what is
/// being decided, and — unlike a two-letter `NO` — no hedge word ("not",
/// "nothing", "none") shares a prefix with either, so a loose match can never
/// turn "Not sure" into a confident verdict.
///
/// These live only inside one prompt→parse round trip. Nothing persists them,
/// so changing them needs no migration.
const String verdictTroubleToken = 'TROUBLE';
const String verdictClearToken = 'CLEAR';

/// Verdict word → `trouble` value.
///
/// [verdictTroubleToken] / [verdictClearToken] are the protocol; the rest are
/// **defensive inbound synonyms, not protocol**. We control what
/// the prompt asks for, not what the model emits — a multilingual model handed
/// a German transcript sometimes answers in the transcript's language, and
/// rejecting that answer does not produce a German-free system: it produces a
/// silent fall-through to the rule classifier (`source: "rule_fallback"`),
/// invisible to the operator. That silent downgrade is exactly what this
/// protocol change exists to remove, so the parser is deliberately more
/// permissive than the prompt.
///
/// Single letters (`Y`, `N`) are deliberately absent: no realistic coverage,
/// and a stray one-letter emission should not decide a cycle.
const Map<String, bool> _verdictWords = {
  verdictTroubleToken: true,
  'YES': true,
  'JA': true,
  verdictClearToken: false,
  'NO': false,
  'NEIN': false,
};

/// Outcome of parsing a raw LLM response for the binary trouble-or-not
/// question. `trouble` is set iff the response's leading word is a
/// recognised verdict (see [_verdictWords]; case-insensitive, leading
/// whitespace / quotes / markdown emphasis and one short `label:` prefix
/// tolerated). Anything else (empty, refusal, hedge, hallucinated text) is
/// [LlmResponseParse.unparseable] — callers must treat that as a
/// classifier failure, not a no-trouble result.
class LlmResponseParse {
  final bool trouble;
  final bool unparseable;

  /// The phrase the model quoted to justify a TROUBLE verdict, exactly as it
  /// wrote it — or null when it quoted nothing, or the verdict was CLEAR.
  ///
  /// This is the model's CLAIM, not a fact: it is unverified here. The
  /// dispatcher checks it against the transcript
  /// ([verifiedEvidence]) and downgrades an unsupported TROUBLE to
  /// not-trouble. Never treat a non-null value here as confirmed evidence.
  final String? evidence;

  const LlmResponseParse._(this.trouble, this.unparseable, this.evidence);

  static const unparseableValue = LlmResponseParse._(false, true, null);

  const LlmResponseParse.trouble({required bool value, this.evidence})
      : trouble = value,
        unparseable = false;
}

/// First run of letters in the text — the response's leading *word*, with
/// any leading whitespace, quotes, or markdown emphasis skipped implicitly.
final RegExp _firstWord = RegExp(r'[a-zA-ZäöüßÄÖÜ]+');

/// One short leading label the model may prefix its verdict with —
/// `Answer:`, `Verdict:`, `Final answer:`, or the same in any language. The
/// rule is structural (at most two words, each at most 12 letters, then a
/// colon) rather than a word list, so it stays language-neutral. Bounded on
/// purpose: an unbounded "strip up to the first colon" would eat the
/// qualifier off a hedge like "I am really not sure about this: TROUBLE" and
/// leave a bare token behind to misparse.
final RegExp _leadingLabel = RegExp(
  r'''^[\s"'`*_#>-]*[a-zA-ZäöüßÄÖÜ]{1,12}(?:[ \t]+[a-zA-ZäöüßÄÖÜ]{1,12})?[ \t]*:''',
);

/// The verdict for [text]'s leading word, or null when it has none or the
/// word is not a recognised verdict.
bool? _verdictOfLeadingWord(String text) {
  final match = _firstWord.firstMatch(text);
  if (match == null) return null;
  return _verdictWords[match.group(0)!.toUpperCase()];
}

/// A quoted run, in any quote style the model has been observed to use —
/// straight, single, German typographic (`„…“`), or guillemets (`«…»`). The
/// content is captured lazily so the FIRST closing quote ends it.
final RegExp _quotedRun = RegExp(
  r'''["'“„«‘]\s*(.+?)\s*["'”“»’]''',
  dotAll: true,
);

/// The phrase the model quoted after its verdict token, or null.
///
/// Prefers a properly quoted run; failing that, takes the remainder after the
/// first `:` as the candidate. That fallback is deliberate leniency (design
/// D3) — the model's quoting discipline is not what protects us, the
/// verification against the transcript is, so it costs nothing to accept a
/// sloppily-formatted claim and let the check reject it on the merits.
String? _extractEvidence(String afterVerdict) {
  final quoted = _quotedRun.firstMatch(afterVerdict);
  if (quoted != null) {
    final inner = quoted.group(1)!.trim();
    if (inner.isNotEmpty) return inner;
  }
  final colon = afterVerdict.indexOf(':');
  if (colon >= 0) {
    final rest = afterVerdict.substring(colon + 1).trim();
    if (rest.isNotEmpty) return rest;
  }
  return null;
}

LlmResponseParse parseLlmResponse(String raw) {
  final direct = _verdictOfLeadingWord(raw);
  if (direct != null) {
    return LlmResponseParse.trouble(
      value: direct,
      // Only a trouble verdict can carry evidence; CLEAR needs no
      // justification and anything trailing it is noise.
      evidence: direct ? _extractEvidence(raw) : null,
    );
  }

  // Second and final attempt: drop one short `label:` prefix and re-read the
  // leading word. Only one, and only a short one — see [_leadingLabel].
  final label = _leadingLabel.firstMatch(raw);
  if (label != null) {
    final tail = raw.substring(label.end);
    final afterLabel = _verdictOfLeadingWord(tail);
    if (afterLabel != null) {
      return LlmResponseParse.trouble(
        value: afterLabel,
        evidence: afterLabel ? _extractEvidence(tail) : null,
      );
    }
  }

  return LlmResponseParse.unparseableValue;
}
