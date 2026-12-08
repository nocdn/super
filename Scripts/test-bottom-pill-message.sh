#!/usr/bin/env bash

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUTPUT="${TMPDIR:-/tmp}/super-bottom-pill-message-tests"

trap 'rm -f "${OUTPUT}"' EXIT

xcrun swiftc \
  -parse-as-library \
  -swift-version 5 \
  "${ROOT}/Shared/SharedUI/Sources/SharedUI/CursorFollowingPanel.swift" \
  "${ROOT}/Shared/SharedUI/Sources/SharedUI/BottomPill.swift" \
  "${ROOT}/Tests/BottomPillMessageTests.swift" \
  -o "${OUTPUT}"

"${OUTPUT}"
