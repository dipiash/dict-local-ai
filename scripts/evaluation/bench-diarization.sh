#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
cache="${DICT_BENCH_DIR:-$HOME/Library/Caches/dict-local-ai/bench}"
venv="$cache/venv"
if [ ! -x "$venv/bin/python" ]; then
  mkdir -p "$cache"
  python3 -m venv "$venv"
  "$venv/bin/pip" install --quiet -r scripts/evaluation/requirements.txt
fi
exec "$venv/bin/python" scripts/evaluation/diarization_baseline.py --base "$cache" "$@"
