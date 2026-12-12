#!/usr/bin/env bash
#
# fetch_benchmark_clips.sh - benchmark clip preparation.
#
# Downloads the configured sources and applies the ffmpeg recipes below.
# Skips clips already on disk; does not update the manifest.
#
# Usage:
#   bash tools/fetch_benchmark_clips.sh
#
# Pre-conditions:
#   - curl, ffmpeg available on PATH.
#   - For restaurant_01, an ambient clip path/URL is configured below.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
DEST="$REPO_ROOT/benchmarks/clips"
mkdir -p "$DEST"

# -- per-clip source URLs. All public domain; provenance
# + reference transcripts live in benchmarks/clips/manifest.json.
# Format: "<clip_id>|<source url>|<start_s>|<end_s>"
# start/end cut a sentence-aligned segment out of the longer source
# recording (word-timestamp verified). Empty url skips the clip.
SOURCES=(
  "quiet_01|https://archive.org/download/verwandlung_mw_0811_librivox/verwandlung_01_kafka_64kb.mp3|27.40|37.30"
  "quiet_02|https://archive.org/download/grimm_maerchen_1_librivox/grimm_124_lebenszeit_64kb.mp3|59.60|67.40"
  "quiet_03|https://archive.org/download/winnetou1_librivox/winnetou1_01_may_64kb.mp3|68.60|80.60"
)
# Ambient clip for restaurant_01 mixing (public domain, Wikimedia Commons
# "File:Restaurant ambience.ogg"). Leave empty to skip the mix.
RESTAURANT_AMBIENCE_URL="https://upload.wikimedia.org/wikipedia/commons/b/b5/Restaurant_ambience.ogg"

require() {
  command -v "$1" >/dev/null 2>&1 \
    || { echo "[fetch] $1 not on PATH; install it first" >&2; exit 2; }
}
require curl
require ffmpeg

download_quiet() {
  local id="$1" url="$2" start="${3:-}" end="${4:-}"
  local out="$DEST/$id.wav"
  if [[ -f "$out" ]]; then
    echo "[skip] $id already on disk"
    return 0
  fi
  if [[ -z "$url" ]]; then
    echo "[skip] $id has no source URL configured (edit fetch_benchmark_clips.sh)"
    return 0
  fi
  echo "[fetch] $id <- $url"
  local tmp
  tmp="$(mktemp --suffix=.in)"
  curl -sfL "$url" -o "$tmp"
  local cut=()
  if [[ -n "$start" && -n "$end" ]]; then
    cut=(-ss "$start" -to "$end")
  fi
  ffmpeg -y "${cut[@]}" -i "$tmp" -ar 16000 -ac 1 -c:a pcm_s16le "$out" >/dev/null 2>&1
  rm -f "$tmp"
  echo "[ok]   $id staged at $out"
}

derive_phone() {
  local src="$DEST/quiet_01.wav"
  local out="$DEST/phone_01.wav"
  if [[ -f "$out" ]]; then
    echo "[skip] phone_01 already on disk"
    return 0
  fi
  if [[ ! -f "$src" ]]; then
    echo "[skip] phone_01: need quiet_01 first"
    return 0
  fi
  echo "[derive] phone_01 from quiet_01"
  ffmpeg -y -i "$src" -ar 8000 -ac 1 \
    -af "aresample=8000,acompressor=ratio=4,highpass=f=300,lowpass=f=3400" \
    -c:a pcm_s16le "$out" >/dev/null 2>&1
  echo "[ok]    phone_01 derived at $out"
}

derive_restaurant() {
  local quiet="$DEST/quiet_02.wav"
  local out="$DEST/restaurant_01.wav"
  if [[ -f "$out" ]]; then
    echo "[skip] restaurant_01 already on disk"
    return 0
  fi
  if [[ ! -f "$quiet" ]]; then
    echo "[skip] restaurant_01: need quiet_02 first"
    return 0
  fi
  if [[ -z "$RESTAURANT_AMBIENCE_URL" ]]; then
    echo "[skip] restaurant_01: no ambience URL configured"
    return 0
  fi
  local amb
  amb="$(mktemp --suffix=.ambience)"
  echo "[fetch] restaurant ambience <- $RESTAURANT_AMBIENCE_URL"
  curl -sfL "$RESTAURANT_AMBIENCE_URL" -o "$amb"
  echo "[derive] restaurant_01 = quiet_02 + ambience(-10dB)"
  # aresample+pan align the (possibly 44.1 kHz stereo) ambience with the
  # 16 kHz mono speech before amix; normalize=0 keeps speech level intact.
  ffmpeg -y -i "$quiet" -i "$amb" -filter_complex \
    "[1:a]aresample=16000,pan=mono|c0=.5*c0+.5*c1,volume=-10dB[bg];[0:a][bg]amix=inputs=2:duration=first:normalize=0" \
    -ar 16000 -ac 1 -c:a pcm_s16le "$out" >/dev/null 2>&1
  rm -f "$amb"
  echo "[ok]    restaurant_01 derived at $out"
}

main() {
  for spec in "${SOURCES[@]}"; do
    local id url start end
    IFS='|' read -r id url start end <<<"$spec"
    download_quiet "$id" "$url" "$start" "$end"
  done
  derive_phone
  derive_restaurant
  echo
  echo "[done] clips dir:"
  ls -la "$DEST"
  echo
  echo "Update benchmarks/clips/manifest.json with each clip's transcript,"
  echo "source URL, licence, and attribution when changing clips."
}

main "$@"
