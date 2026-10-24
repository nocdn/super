#!/bin/bash
set -euo pipefail
ROOT="$(builtin cd "$(dirname "$0")/.." && pwd)"
TARGET="$HOME/Library/Application Support/bartoszbak.org.Super/Granite-Speech-5.0-2B"
exec /bin/bash "$ROOT/GraniteRuntime/bootstrap.sh" "$TARGET" "$@"
