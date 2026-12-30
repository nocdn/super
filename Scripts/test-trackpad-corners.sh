#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP_DIRECTORY="$(mktemp -d "${TMPDIR:-/tmp}/super-trackpad-corner-tests.XXXXXX")"
trap 'rm -rf "${TEMP_DIRECTORY}"' EXIT

xcrun swiftc \
  "${ROOT}/Super/MiddleClickContactFilter.swift" \
  "${ROOT}/Super/TrackpadCornerActions.swift" \
  "${ROOT}/Super/TrackpadCornerDoubleTap.swift" \
  "${ROOT}/Super/TrackpadCornerClickFilter.swift" \
  "${ROOT}/Tests/TrackpadCornerDoubleTapTests.swift" \
  -framework CoreGraphics \
  -parse-as-library \
  -o "${TEMP_DIRECTORY}/tests"

"${TEMP_DIRECTORY}/tests"
