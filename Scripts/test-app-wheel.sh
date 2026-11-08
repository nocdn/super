#!/usr/bin/env bash

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUTPUT="${TMPDIR:-/tmp}/super-app-wheel-tests"

trap 'rm -f "${OUTPUT}"' EXIT

xcrun swiftc \
  "${ROOT}/Super/DictateShortcut.swift" \
  "${ROOT}/Super/AppWheelShortcut.swift" \
  "${ROOT}/Super/AppWheelThreeFingerHold.swift" \
  "${ROOT}/Super/AppWheelGeometry.swift" \
  "${ROOT}/Super/AppWheelPlacementMemory.swift" \
  "${ROOT}/Tests/AppWheelTests.swift" \
  -framework AppKit \
  -framework Carbon \
  -framework CoreGraphics \
  -parse-as-library \
  -o "${OUTPUT}"

"${OUTPUT}"
