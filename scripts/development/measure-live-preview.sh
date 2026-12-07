#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
audio=${1:-}
runs=${2:-10}
report=${3:-"${TMPDIR:-/tmp}/live-preview-latency.json"}
long_runs=${4:-3}
work=$(mktemp -d "${TMPDIR:-/tmp}/live-preview-audio.XXXXXX")
trap 'rm -rf "$work"' EXIT
phrase="I am dictating a short note to check the live preview. The first point is that the final text must stay the same. The second point is that the recognizer should not wait for the preview when I stop speaking. The third point is that a long dictation keeps working, because only the last seconds of audio are decoded. Please send the summary to the team before the meeting on Thursday afternoon."
speak() { say -r 170 --file-format=WAVE --data-format=LEI16@16000 -o "$1" "$2"; }
if [ -z "$audio" ] || [ "$audio" = "-" ]; then
  audio="$work/speech.wav"
  speak "$audio" "$phrase"
fi
long_options=()
if [ "$long_runs" -gt 0 ]; then
  long_text=""
  for _ in 1 2 3 4 5 6 7 8 9 10; do long_text="$long_text $phrase"; done
  speak "$work/long.wav" "$long_text"
  long_options=(--long-audio "$work/long.wav" --long-runs "$long_runs")
fi
/usr/bin/arch -arm64 swift build --scratch-path .build/apple-silicon --arch arm64 --product DictLocalAI >&2
binary="$(/usr/bin/arch -arm64 swift build --scratch-path .build/apple-silicon --arch arm64 --show-bin-path)/DictLocalAI"
/usr/bin/arch -arm64 "$binary" --measure-dictation-latency "$audio" --runs "$runs" --report-json "$report" ${long_options[@]+"${long_options[@]}"}
