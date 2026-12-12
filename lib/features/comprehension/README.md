# `comprehension`

The dispatcher classifies a transcribed snippet for signs of difficulty understanding speech. A transcript reliability gate runs before the on-device Gemma classifier; deterministic cues provide fallback and can complement a negative model verdict. Model files may be downloaded during setup; inference and rule matching run locally.

## Contract

`ComprehensionDispatcher.classify()` takes an `SttResult` and optional detected speech duration, and returns a `Classification` with a trouble verdict, source and latency. LLM timeouts and unparseable answers fall back to the rule classifier. A previous inference may continue after a timeout; while it is still busy, later calls use the rule fallback.

| Source | Meaning |
|---|---|
| `llm` | The LLM verdict was accepted, or its unsupported trouble evidence was rejected without a matching rule cue. |
| `rule_fallback` | The LLM was unavailable, busy, timed out or returned no recognisable verdict; the cue matcher decided. |
| `rule_complement` | The LLM answered clear or its evidence was rejected, but a verified rule cue matched. |
| `speech_gated` | The detection engine skipped transcription and classification because the window had less than 2 seconds of detected speech. |
| `transcript_unreliable` | The reliability gate rejected the transcript before classification. |

A cue match is not necessarily a true incident. The model must support a `TROUBLE` verdict with evidence verified against the transcript and the cue rules.

## Verdict protocol

The prompt asks for `TROUBLE` or `CLEAR`, with quoted evidence for trouble. The parser also accepts `YES`/`NO` and `JA`/`NEIN`, and tolerates quotes, markdown emphasis and one short leading label. An unrecognisable verdict falls back to the rules. The prompt includes German and English examples.

## Model and bounds

- Gemma 4 E2B IT (`gemma-4-E2B-it.litertlm`) runs through `flutter_gemma`.
- The default LLM timeout is 20 seconds. The timeout limits waiting, not the lifetime of the underlying inference.
- The default session budget is 1024 tokens for prompt and reply. The transcript is limited to 2016 characters, keeping its most recent text when truncated; see `prompts.dart` and `llm_model_config.dart`.
