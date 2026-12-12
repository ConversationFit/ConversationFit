# ConversationFit

A privacy-first mobile app that detects moments of difficulty understanding speech in real conversations and relates them to the acoustic conditions of the situation, as a basis for individualised hearing aid optimisation. All processing runs on the smartphone.

## Features

- **Detection:** on-device speech recognition (Whisper) and a compact language model (Gemma) analyse transcript excerpts for signs of difficulty understanding speech, backed by rule-based cues.
- **Analysis and learning:** spectral analysis from 125 Hz to 8 kHz with signal-to-noise ratio per frequency band, noise level classification (quiet, moderate, loud), and an on-device model that links difficulties to acoustic conditions.
- **Review:** recorded moments can be played back, re-transcribed and flagged manually.
- **Insights:** results per noise level, a frequency profile and a simulation of hearing aid adjustments as a proof of concept.
- **Settings:** recording windows, speech models, retention, reminders, export and deletion.

## Privacy

Audio and transcripts are processed on the device and are not uploaded. Analysis metadata is stored in an encrypted database. Audio and transcript files for review are kept in app-private storage and can be deleted in the app; temporary files are cleaned up automatically. Model files are downloaded once when needed.

## Build

Requires the Flutter stable SDK.

```
flutter pub get
flutter build apk
```

The Whisper and Gemma models are downloaded by the app at runtime. The Silero VAD model ships in `assets/models/`.

## Documentation

[`ARCHITECTURE.md`](./ARCHITECTURE.md) describes the pipeline, storage and terminology.

## Licence

MIT. See [`LICENSE`](./LICENSE). Third-party components: [`THIRD_PARTY_NOTICES.md`](./THIRD_PARTY_NOTICES.md).

## Funding & acknowledgements

ConversationFit is funded by the German Federal Ministry of Research, Technology and Space (BMFTR) through the **Prototype Fund**, the funding programme for public interest open source software based on the BMFTR guideline *Software Sprint*. The funding is administered by VDI/VDE Innovation + Technik GmbH as Projektträger. The project is carried out by Open Solutions Lab.

<p>
  <img src="https://conversationfit.github.io/assets/bmftr-foerderlogo-en.png" alt="With funding from the Federal Ministry of Research, Technology and Space" height="120">
  &nbsp;&nbsp;&nbsp;
  <img src="https://conversationfit.github.io/assets/prototypefund-logo.svg" alt="Prototype Fund" height="40">
</p>
