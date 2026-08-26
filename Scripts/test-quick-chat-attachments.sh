#!/usr/bin/env bash

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUTPUT="${TMPDIR:-/tmp}/super-quick-chat-attachment-tests"

trap 'rm -f "${OUTPUT}"' EXIT

xcrun swiftc \
  -parse-as-library \
  -swift-version 5 \
  -default-isolation MainActor \
  "${ROOT}/Super/QuickChat/ChatAttachment.swift" \
  "${ROOT}/Tests/QuickChatAttachmentStorageTests.swift" \
  -o "${OUTPUT}"

"${OUTPUT}"
