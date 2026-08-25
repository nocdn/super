#!/usr/bin/env bash

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUTPUT="${TMPDIR:-/tmp}/snap-sampled-color-tests"

trap 'rm -f "${OUTPUT}"' EXIT

xcrun swiftc \
  "${ROOT}/snap/Services/PixelBuffer.swift" \
  "${ROOT}/snap/Models/CapturePointerPolicy.swift" \
  "${ROOT}/snap/Models/SampledColor.swift" \
  "${ROOT}/snap/Models/ColorPickerPixelSample.swift" \
  "${ROOT}/Tests/SampledColorTests.swift" \
  -o "${OUTPUT}"

"${OUTPUT}"
