# `benchmarks/clips/` - STT benchmark clip set

Source clips for the German STT WER benchmark, covering quiet-room, phone
and restaurant channels. See [`manifest.json`](manifest.json) for reference
transcripts, source URLs, licences and attribution.

## Prepare the clips

From the repository root, with `curl` and `ffmpeg` on PATH, run:

```bash
bash tools/fetch_benchmark_clips.sh
```

The script downloads the configured sources and derives the channel variants.
It skips each WAV that already exists; it does not check or replace its
contents. The script does not update the manifest: update the transcripts,
source URLs, licences and attribution there manually when changing clips.
