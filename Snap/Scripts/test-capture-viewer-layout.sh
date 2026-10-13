#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUTPUT="$(mktemp -d "${TMPDIR:-/tmp}/snap-capture-viewer-layout.XXXXXX")"
trap 'rm -rf "${OUTPUT}"' EXIT

xcrun swiftc \
  "${ROOT}/snap/Overlay/CaptureViewerLayout.swift" \
  "${ROOT}/snap/Overlay/CaptureViewerZoom.swift" \
  "${ROOT}/snap/Overlay/CaptureViewerInfo.swift" \
  "${ROOT}/snap/Models/PreviewSaveRequest.swift" \
  "${ROOT}/snap/Overlay/CaptureViewerSavePlan.swift" \
  "${ROOT}/snap/Overlay/CaptureViewerAnnotation.swift" \
  "${ROOT}/snap/Overlay/CaptureViewerMarkupTiming.swift" \
  "${ROOT}/snap/Overlay/CaptureViewerCrop.swift" \
  "${ROOT}/snap/Models/SymmetricExpansion.swift" \
  "${ROOT}/snap/Overlay/CaptureViewerTrim.swift" \
  "${ROOT}/Tests/CaptureViewerLayoutTests.swift" \
  -o "${OUTPUT}/tests"
"${OUTPUT}/tests"
