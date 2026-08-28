#!/usr/bin/env bash

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUTPUT="${TMPDIR:-/tmp}/snap-window-capture-selection-tests"

trap 'rm -f "${OUTPUT}"' EXIT

xcrun swiftc \
  "${ROOT}/snap/Services/WindowCaptureSelection.swift" \
  "${ROOT}/Tests/WindowCaptureSelectionTests.swift" \
  -o "${OUTPUT}"

"${OUTPUT}"
