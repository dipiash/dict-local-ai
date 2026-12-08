#!/usr/bin/env bash
set -euo pipefail
if [ "$#" -lt 3 ]; then
  echo "Usage: $0 <audio-or-video-file> file|meeting <output-json> [extra options]" >&2
  exit 2
fi
absolute() { case "$1" in /*) printf '%s' "$1" ;; *) printf '%s/%s' "$PWD" "$1" ;; esac; }
audio_path=$(absolute "$1")
output_path=$(absolute "$3")
cd "$(dirname "$0")/../.."

if [ -n "${DICT_RECOGNIZER_BINARY:-}" ]; then
  binary="$DICT_RECOGNIZER_BINARY"
else
  /usr/bin/arch -arm64 swift build --scratch-path .build/apple-silicon --arch arm64 --product DictLocalAI >&2
  binary="$(/usr/bin/arch -arm64 swift build --scratch-path .build/apple-silicon --arch arm64 --show-bin-path)/DictLocalAI"
fi

DICT_CODE_SHA=$(git rev-parse HEAD 2>/dev/null || echo unknown)
if [ -n "$(git status --porcelain 2>/dev/null)" ]; then DICT_CODE_DIRTY=1; else DICT_CODE_DIRTY=0; fi
export DICT_CODE_SHA DICT_CODE_DIRTY
exec /usr/bin/arch -arm64 "$binary" --recognize-audio "$audio_path" --recognition-mode "$2" --report-json "$output_path" "${@:4}"
