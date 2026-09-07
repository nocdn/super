#!/usr/bin/env bash

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUTPUT="${TMPDIR:-/tmp}/super-right-option-hold-tests"

trap 'rm -f "${OUTPUT}"' EXIT

xcrun swiftc \
  "${ROOT}/Super/DictateShortcut.swift" \
  "${ROOT}/Super/DictateSyntheticEvent.swift" \
  "${ROOT}/Super/RightOptionHoldState.swift" \
  "${ROOT}/Super/RightOptionHoldMonitor.swift" \
  "${ROOT}/Super/SuperLog.swift" \
  "${ROOT}/Tests/RightOptionHoldStateTests.swift" \
  -framework AppKit \
  -framework Carbon \
  -framework CoreGraphics \
  -o "${OUTPUT}"

"${OUTPUT}"
