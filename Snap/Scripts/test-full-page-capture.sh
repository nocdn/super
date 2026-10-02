#!/usr/bin/env bash

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUTPUT="${TMPDIR:-/tmp}/snap-full-page-capture-tests"

trap 'rm -f "${OUTPUT}"' EXIT

# Unoptimised, as the app's Debug build runs it.
xcrun swiftc -Onone \
  "${ROOT}/Tests/FullPageCaptureTestShims.swift" \
  "${ROOT}/snap/Services/VerticalImageStitcher.swift" \
  "${ROOT}/snap/Overlay/PreviewThumbnail.swift" \
  "${ROOT}/Tests/FullPageCaptureTests.swift" \
  -o "${OUTPUT}"

"${OUTPUT}"
