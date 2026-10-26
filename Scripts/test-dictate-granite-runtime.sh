#!/usr/bin/env bash
set -euo pipefail
ROOT="$(builtin cd "$(dirname "$0")/.." && pwd)"
SUPPORT="${1:-$HOME/Library/Application Support/bartoszbak.org.Super/Granite-Speech-5.0-2B}"
if [[ ! -x "$SUPPORT/venv/bin/python" || ! -d "$SUPPORT/vendor" ]]; then
  echo "Usage: $0 [installed Granite support directory]" >&2
  echo "Set up Granite first; these tests use its Python dependencies, without loading model weights." >&2
  exit 1
fi
export PYTHONPATH="$SUPPORT/vendor"
export PYTHONDONTWRITEBYTECODE=1
export HF_HUB_OFFLINE=1
"$SUPPORT/venv/bin/python" "$ROOT/Tests/DictateGraniteSetupTests.py"
"$SUPPORT/venv/bin/python" "$ROOT/Tests/DictateGraniteWorkerTests.py"
"$SUPPORT/venv/bin/python" "$ROOT/Tests/DictateGraniteDraftTests.py"
"$SUPPORT/venv/bin/python" "$ROOT/Tests/DictateGraniteDecodeTests.py"
"$SUPPORT/venv/bin/python" "$ROOT/Tests/DictateGraniteProjectionTests.py"
