import 'llm_response_parser.dart' show verdictClearToken, verdictTroubleToken;

/// Hard character budget for the transcript embedded by
/// [classifierPrompt]. Derived from `LlmModelSpec.maxTokens` (1024):
/// reserve **352** tokens for the boilerplate + verdict-with-quote reply +
/// safety, leaving 672 for the transcript, at a conservative 3 chars per
/// token → (1024 − 352) × 3 = 2016. This bounds transcript input against
/// the session token budget; the character-to-token ratio is an estimate.
/// Keep in sync with `LlmModelSpec.maxTokens` and re-check after prompt edits.
const int maxTranscriptChars = 2016;

/// Production classifier prompt. Language-neutral verdict tokens and
/// multilingual examples allow transcripts in different languages while
/// keeping German detection supported. The response parser accepts additional
/// synonyms defensively, but the prompt requests the canonical tokens.
///
/// Long transcripts are truncated to their most recent [maxTranscriptChars]
/// characters, marked with a leading `…`, to limit prompt size.
String classifierPrompt(String transcript) {
  // Bound the transcript here — the single point it enters a prompt — so
  // both the real-model and injected/test paths inherit the guarantee.
  final bounded = transcript.length > maxTranscriptChars
      ? '…${transcript.substring(transcript.length - maxTranscriptChars)}'
      : transcript;
  return 'Decide whether the speaker is having difficulty understanding what '
      'was said. The transcript may be in any language.\n'
      '\n'
      'Answer $verdictClearToken unless the transcript contains an explicit '
      'phrase where the speaker signals they did not understand. If '
      '$verdictTroubleToken, you MUST quote that phrase, copied word-for-word '
      'from the transcript. Do not invent or paraphrase the quote — if you '
      'cannot copy such a phrase out of the transcript, the answer is '
      '$verdictClearToken.\n'
      '\n'
      'Answer with exactly one of:\n'
      '$verdictTroubleToken: "<phrase copied from the transcript>"\n'
      '$verdictClearToken\n'
      '\n'
      'Examples:\n'
      '  "Hä? Was hast du gesagt?" -> $verdictTroubleToken: "Was hast du gesagt?"\n'
      '  "Sorry, what did you say?" -> $verdictTroubleToken: "what did you say"\n'
      '  "Das ist klar verstanden." -> $verdictClearToken\n'
      '  "Got it, thanks." -> $verdictClearToken\n'
      '  "Sorry, das war zu leise." -> $verdictTroubleToken: "das war zu leise"\n'
      '  "Wie meinst du das?" -> $verdictTroubleToken: "Wie meinst du das?"\n'
      '  "Du meinst die Übersetzung?" -> '
      '$verdictTroubleToken: "Du meinst die Übersetzung?"\n'
      '  "Wann kommst du morgen?" -> $verdictClearToken\n'
      '\n'
      'Sentence: "$bounded"\n'
      '\n'
      'Answer:';
}
