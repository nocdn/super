#!/usr/bin/env bash

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUTPUT="${TMPDIR:-/tmp}/super-cursor-attachment-layout-tests"

trap 'rm -f "${OUTPUT}"' EXIT

xcrun swiftc \
  "${ROOT}/Shared/SharedUI/Sources/SharedUI/CursorFollowingPanel.swift" \
  "${ROOT}/Tests/CursorAttachmentLayoutTests.swift" \
  -o "${OUTPUT}"

"${OUTPUT}"
