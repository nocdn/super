#!/usr/bin/env bash

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUTPUT="${TMPDIR:-/tmp}/snap-recording-frame-rate-tests"

trap 'rm -f "${OUTPUT}"' EXIT

xcrun swiftc \
  "${ROOT}/snap/Models/RecordingFrameRate.swift" \
  "${ROOT}/Tests/RecordingFrameRateTests.swift" \
  -o "${OUTPUT}"

"${OUTPUT}"
