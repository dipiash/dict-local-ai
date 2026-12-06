#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
python3 -B -I scripts/evaluation/silero_coreml.py check-paths
command -v uv >/dev/null || { echo "uv is required (CPython 3.12 for coremltools): https://docs.astral.sh/uv/" >&2; exit 2; }
bench="$HOME/Library/Caches/dict-local-ai/bench"
venv="$bench/venv-silero-coreml"
export UV_CACHE_DIR="$bench/uv-cache" UV_PYTHON_INSTALL_DIR="$bench/uv-python"
[ -x "$venv/bin/python" ] || uv venv --quiet --python 3.12 "$venv"
uv pip sync --quiet --require-hashes --python "$venv/bin/python" \
  scripts/evaluation/requirements-silero-coreml.txt scripts/evaluation/requirements-silero.txt
exec "$venv/bin/python" -B -I scripts/evaluation/silero_coreml.py "$@"
