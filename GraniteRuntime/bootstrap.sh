#!/bin/bash
set -euo pipefail
RESOURCE_DIR="$(builtin cd "$(dirname "$0")" && pwd)"
TARGET="$1"
shift
[[ "$(uname -m)" == arm64 ]] || { echo "Granite Speech requires Apple silicon." >&2; exit 1; }
mkdir -p "$TARGET/bin"
printf '%s\n' '{"event":"setup","stage":"Preparing local speech tools…"}'
UV=""
for candidate in "$TARGET/bin/uv" /opt/homebrew/bin/uv /usr/local/bin/uv; do
  if [[ -x "$candidate" ]]; then UV="$candidate"; break; fi
done
if [[ -z "$UV" ]]; then
  TEMP_DIR="$(mktemp -d "$TARGET/.tools.XXXXXX")"
  trap 'rm -rf "$TEMP_DIR"' EXIT
  /usr/bin/curl --fail --location --retry 2 --silent --show-error \
    https://github.com/astral-sh/uv/releases/download/0.12.10/uv-aarch64-apple-darwin.tar.gz \
    -o "$TEMP_DIR/uv.tar.gz"
  printf '%s  %s\n' 51c6170e8e3a01cef9f33b94f582b7b81ac65046f55d40afb35f9cff5a68c179 "$TEMP_DIR/uv.tar.gz" \
    | /usr/bin/shasum -a 256 -c -
  /usr/bin/tar -xzf "$TEMP_DIR/uv.tar.gz" -C "$TEMP_DIR"
  /usr/bin/install -m 755 "$TEMP_DIR/uv-aarch64-apple-darwin/uv" "$TARGET/bin/uv"
  UV="$TARGET/bin/uv"
fi
export UV_PYTHON_INSTALL_DIR="$TARGET/python"
export UV_CACHE_DIR="$TARGET/cache"
export HF_HUB_DISABLE_TELEMETRY=1
export PYTHONDONTWRITEBYTECODE=1
printf '%s\n' '{"event":"setup","stage":"Installing the local speech runtime…"}'
if [[ ! -x "$TARGET/venv/bin/python" ]]; then
  "$UV" venv --managed-python --python 3.12.13 "$TARGET/venv"
fi
"$UV" pip install --python "$TARGET/venv/bin/python" --no-deps -r "$RESOURCE_DIR/requirements.lock"
"$TARGET/venv/bin/python" -u "$RESOURCE_DIR/setup.py" "$TARGET" "$@"
