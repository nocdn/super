#!/usr/bin/env bash

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUTPUT="${TMPDIR:-/tmp}/super-quick-chat-stream-publication-buffer-tests"

trap 'rm -f "${OUTPUT}"' EXIT

xcrun swiftc \
  -parse-as-library \
  -swift-version 5 \
  "${ROOT}/Super/QuickChat/QuickChatStreamPublicationBuffer.swift" \
  "${ROOT}/Tests/QuickChatStreamPublicationBufferTests.swift" \
  -o "${OUTPUT}"

"${OUTPUT}"
