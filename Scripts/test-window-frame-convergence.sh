#!/usr/bin/env bash

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUTPUT="${TMPDIR:-/tmp}/super-window-frame-convergence-tests"

trap 'rm -f "${OUTPUT}"' EXIT

xcrun swiftc \
  "${ROOT}/Super/WindowFrameConvergence.swift" \
  "${ROOT}/Tests/WindowFrameConvergenceTests.swift" \
  -framework CoreGraphics \
  -o "${OUTPUT}"

"${OUTPUT}"
