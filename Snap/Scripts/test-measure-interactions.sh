#!/usr/bin/env bash

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUTPUT="${TMPDIR:-/tmp}/snap-measure-interaction-tests"

trap 'rm -f "${OUTPUT}"' EXIT

xcrun swiftc \
  "${ROOT}/snap/Models/Guide.swift" \
  "${ROOT}/snap/Models/Measurement.swift" \
  "${ROOT}/snap/Models/Tolerance.swift" \
  "${ROOT}/snap/Models/MeasurementEditHistory.swift" \
  "${ROOT}/snap/Models/PostSelectionShortcutPolicy.swift" \
  "${ROOT}/snap/Models/EscapeHotKeyPolicy.swift" \
  "${ROOT}/snap/Overlay/SelectionActionBarLayout.swift" \
  "${ROOT}/snap/Services/GuideCaptureGeometry.swift" \
  "${ROOT}/snap/Services/PixelBuffer.swift" \
  "${ROOT}/snap/Services/EdgeDetector.swift" \
  "${ROOT}/Tests/MeasureInteractionTests.swift" \
  -o "${OUTPUT}"

"${OUTPUT}"
