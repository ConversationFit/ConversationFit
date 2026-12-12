# Architecture

The detection pipeline and its main terms. Values are code defaults; the linked
implementation is the authority if they drift.

Entry point: [`lib/detection_engine.dart`](lib/detection_engine.dart).

```mermaid
%%{init: {"flowchart": {"nodeSpacing": 30, "rankSpacing": 25}}}%%
flowchart TB
  MIC["<b>Mic route</b><br/>hearing aid, BT headset, wired, phone<br/>follows device changes"]
  CAP["<b>Rolling buffer</b><br/>mic audio in RAM, default 180&nbsp;s<br/>cycles start every 30 s by default"]
  VAD("<b>VAD speech gate</b><br/>Silero VAD<br/>under 2 s speech: skip STT and SLM")
  STT["<b>STT</b><br/>whisper.cpp, live base<br/>review small, Turbo when available"]
  REL["<b>Transcript reliability gate</b><br/>rejects unreliable text"]
  LLM("<b>SLM / LLM</b> (->NUI)<br/>Gemma 4 E2B, on device<br/>answers TROUBLE or CLEAR, must quote the phrase")
  EVID("<b>Evidence gate</b><br/>quote matches a cue-bearing transcript clause?")
  RULE("<b>Cue matcher</b> (rule-based)<br/>known trouble phrases and questions<br/>a cue also overrides an LLM CLEAR")
  DSP["<b>DSP</b><br/>SNR over 8 bands = freq_summary<br/>noise level quiet, moderate, loud"]
  RES["<b>Verdict and source</b><br/>llm, rule_fallback, rule_complement,<br/>speech_gated, transcript_unreliable"]
  FLAG["<b>Manual flag</b><br/>replay, scrub, confirm"]
  EV[("<b>Event</b>, one per cycle, encrypted<br/>metadata only: difficulty, noise level,<br/>freq_summary, source, mic")]
  BUN[("<b>NUI bundle</b>, app-private<br/>audio + transcript + snapshot<br/>marked window and context")]
  CYC[("<b>Recorded cycle</b>, app-private<br/>audio + transcript + snapshot")]
  OUT["<b>Record, NUIs, History, Insights</b> + Settings<br/>export, wipe<br/>learned difficulty per noise level<br/>EQ curve + HA simulation"]
  REV["<b>NUI review</b><br/>play, seek, re-transcribe, marked window"]
  PASS["<b>After-stop pass</b><br/>review transcripts and re-detection"]

  MIC --> CAP
  CAP --> VAD
  CAP --> DSP
  CAP -->|"on user action"| FLAG
  VAD -->|"no, speech_gated"| RES
  VAD -->|"yes"| STT
  STT --> REL
  REL -->|"unreliable"| RES
  REL -->|"accepted"| LLM
  LLM -->|"CLEAR"| RES
  LLM -->|"TROUBLE + quote"| EVID
  LLM -->|"timeout, unparseable"| RULE
  EVID -->|"verified"| RES
  EVID -->|"not found, CLEAR"| RES
  LLM -->|"CLEAR + verified cue"| RULE
  RULE -->|"cue hit"| RES
  RULE -->|"no cue, CLEAR"| RES
  DSP --> RES
  RES --> EV
  RES --> CYC
  CYC --> PASS
  PASS --> BUN
  RES -->|"difficult"| BUN
  FLAG --> BUN
  BUN --> REV
  EV --> OUT
```

Each judged cycle normally records an event and a cycle recording. An NUI
bundle can be created for a detection or a manual flag; bundle persistence is
controlled separately. The after-stop pass reviews eligible cycles and may
create further bundles.

The Android app targets arm64 for the Gemma runtime. The repository also
contains an iOS 16+ project with channel implementations and Whisper sources.
Models are downloaded as needed; playback can use a loopback HTTP proxy. The
[README](README.md#privacy) summarises storage and privacy.
User-adjustable defaults are in
[`app_settings.dart`](lib/features/settings/app_settings.dart); build-time
feature switches are in [`feature_flags.dart`](lib/features/settings/feature_flags.dart).

## Models & inference

| Term | What it is here |
|---|---|
| **STT** | Speech-to-text: vendored whisper.cpp v1.9.5 / GGML. Live choices are `tiny`, `base`, `small`; review also offers `turbo` (large-v3-turbo, `q5_0`). Selectable quantizations are `fp16`, `q5_1`, `q8_0`. Defaults are live `base`, review `small`, and `q5_1`. See [`lib/features/stt/`](lib/features/stt/). |
| **LLM / SLM** | Large / small language model: Gemma 4 E2B (`.litertlm`, via `flutter_gemma`) classifies transcripts on device using the GPU backend (`PreferredBackend.gpu`); the model is released at stop. See [`lib/features/comprehension/`](lib/features/comprehension/). |
| **VAD** | Voice-activity detection: Silero VAD v5 (`assets/models/silero_vad.onnx`). The live speech gate skips STT and the LLM for windows with under 2 s of detected speech. Review-time speech regions filter Whisper lines outside detected speech. |
| **MLP** | Multi-layer perceptron: the pure-Dart model that learns difficulty propensity per noise level. Bootstrapped from synthetic priors, trained and persisted on device. See [`lib/features/learning/`](lib/features/learning/). |
| **WER** | Word error rate: Levenshtein over normalised words (umlaut/ß aware). How STT quality is scored into `benchmarks/ap1_stt.json`. |

## Audio & DSP

| Term | Meaning |
|---|---|
| **Mic route** | Capture prefers hearing aid, then Bluetooth headset, then wired headset, then the phone mic. [`mic_route.dart`](lib/features/audio_capture/mic_route.dart) decides, `MicRouter` holds the route, `MicRoute.kt` routes. It follows device changes while recording, and a mic that delivers no audio is skipped. Events store the mic in the `mic` field (schema v5). |
| **Rolling buffer** | RAM-only ring buffer of recent audio. Default `rollingWindowSeconds` 180 s (bounds 60–600). Never written to disk by the capture module. |
| **Cycle** | One automatic detection pass. Default `cycleIntervalSeconds` 30 s (bounds 30–600). |
| **Snippet / chunk window** | The slice of buffer one cycle analyses. Default `chunkWindowSeconds` 30 s. |
| **Retrospect window** | How much audio *before* the trigger goes into an NUI bundle. Default `retrospectWindowSeconds` 120 s. |
| **FFT** | One spectral pass per snippet over 125 Hz – 8 kHz. |
| **SNR** | Per-band peak-to-median spectral contrast, computed over 8 logarithmic bands (edges 125·2^0.75k Hz). See [`lib/features/analysis/band_snr.dart`](lib/features/analysis/band_snr.dart). |
| **`freq_summary`** | Compact per-band peak/median audio SNR values stored on events. These describe recorded audio, not a measured hearing-deficit profile. |
| **Noise level** | Each cycle stores its RMS level; [`noise_level.dart`](lib/features/analysis/noise_level.dart) reads it as `NoiseLevel` quiet, moderate or loud. Insights and the difficulty model group by it. |
| **Reliability gate** | Rejects live transcripts that are not trustworthy, for example a phrase loop; the cycle is not classified (`transcript_unreliable`). Eligible cycles can be transcribed again after stop. See [`transcript_reliability.dart`](lib/features/comprehension/transcript_reliability.dart). |

## App concepts

| Term | Meaning |
|---|---|
| **Event** | A metadata-only row normally written to the encrypted store per cycle, difficult or not: timestamp, difficulty flag, noise level, mic, `freq_summary`. It backs History, Insights and the learned model. |
| **NUI** | A no-understanding incident: a cycle judged difficult or flagged by the user. NUI bundle persistence is controlled in Settings. Some stored identifiers retain the name `incident`. |
| **NUI bundle** | An app-private folder with `audio.wav`/`audio.m4a`, `transcript.txt` and `snapshot.json` (the analysis at that moment). They are stored in app-private storage, outside the encrypted database. Bundles are assembled in a temp directory and moved into place. They are deletable in-app; the default retention is 50 bundles, oldest pruned first. |
| **Marked window** | The part of a bundle's audio its trigger refers to: `snapshot.json`'s `marked_window`, in ms from the audio's start. For auto-detection it is the judged snippet, with available audio before and after it for context; for a manual flag it is a point at the confirmed position. Older bundles can lack this field. |
| **`source`** | How a verdict was reached: `llm` = the model answered, including a rejected unsupported trouble verdict with no complementary cue; `rule_fallback` = the model was unavailable, busy, timed out or returned an unparseable answer; `rule_complement` = a rule cue matched after a clear verdict or rejected evidence; `speech_gated` = under 2 s of detected speech; `transcript_unreliable` = the reliability gate rejected the transcript. See [`comprehension_dispatcher.dart`](lib/features/comprehension/comprehension_dispatcher.dart). |
| **Cue** | A phrase or pattern that can signal comprehension trouble, such as `hä`, `wie bitte` or a clarification question. A cue hit is a match, not a judgement. The rule classifier uses it for fallback and to complement a clear LLM result. See [`rule_classifier.dart`](lib/features/comprehension/rule_classifier.dart). |
| **`TROUBLE` / `CLEAR`** | The verdict tokens requested from the LLM. A trouble verdict requires verified evidence. |
| **`stt_inbox`** | The temporary disk handoff to the Whisper runtime. NUI bundles and cycle recordings also store audio on disk. |
| **EQ curve** | A visual equaliser mockup derived from average recorded per-band SNR, not a hearing assessment or prescription. |
| **HA simulation** | Simulated hearing-aid adjustment preview, a proof of concept for later device integration. No Bluetooth, no control of any real device. |
| **Session / recorded cycle** | `SessionRecorder` writes judged cycles for after-stop processing. Test-session recording retains them, with a default limit of 1000 sessions; otherwise cleanup removes finalized cycles after a pass and sweeps cycles older than 360 minutes at app start or after a pass. Cleanup may be delayed by interruption or failure. The setting defaults on in debug, off in release. |
| **After-stop pass** | `PendingReviewRunner` reviews provisional bundles and re-transcribes eligible cycles for rule-based re-detection. It uses staged Turbo when there are at most 12 candidates, otherwise the configured review model. An interrupted pass can resume from `pending_pass.json`. |
| **Per-model transcripts** | NUI `transcript.txt` starts with live text and can be replaced by review transcription. Recorded cycles keep review text in `review_transcript.txt`; Turbo text uses `transcript_turbo.txt`. Review headers include model and decode time; snapshots carry `stt_ms` and `stt_model`. |
| **Start order** | Start opens the mic and starts recording first; the models warm up in the background, cycles wait for them, and a failing model stops the session with `modelUnavailable`. |
| **Tabs** | **Record** (switch, status, run snippet), **NUIs**, **History** (cycles, events), **Insights** (tables, learning), plus **Settings**. |
