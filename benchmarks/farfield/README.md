# `benchmarks/farfield/`

Synthetic far-field derivations of the public `quiet_room` clips in
`benchmarks/clips/`, for measuring STT changes in the regime this app
actually runs in.

## Why a second clip set

`benchmarks/clips/` holds close-mic studio reads (LibriVox). They are
useful for checking model operation, but do not exercise the reverberation,
noise, low levels and silence that can affect far-field transcription.

## What is in here

The WAVs are derived and gitignored. From the repository root, fetch the
base clips and resolve Flutter dependencies before generating them:

```bash
bash tools/fetch_benchmark_clips.sh
flutter pub get
dart run tools/make_farfield_clips.dart
```

The generator seeds its PRNG per clip and condition using a stable hash.
Results also depend on the base audio and the tools used to prepare and
generate it.

Each source clip is rendered in three conditions:

| condition | RT60 | SNR | stands for |
|---|---|---|---|
| `mild` | 0.30 s | 16 dB | same room, close |
| `room` | 0.45 s | 10 dB | a moderate far-field condition |
| `hard` | 0.65 s | 6 dB | a more difficult far-field condition |

Compare conditions to see whether a change helps across different levels of difficulty.

Every clip keeps its source clip's reference transcript, so WER is measurable.
Provenance and licence (public domain, LibriVox) carry over from
`benchmarks/clips/manifest.json`; see that file for attribution.

## Scope

The synthetic room uses one exponentially decaying impulse response,
stationary pink noise and a fixed hum. It is meant for relative comparisons
of STT changes; on-device results are measured separately.
