#!/usr/bin/env bash

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUTPUT="${TMPDIR:-/tmp}/super-quick-chat-user-message-edit-policy-tests"

trap 'rm -f "${OUTPUT}"' EXIT

xcrun swiftc \
  -parse-as-library \
  -swift-version 5 \
  "${ROOT}/Super/QuickChat/QuickChatUserMessageEditPolicy.swift" \
  "${ROOT}/Tests/QuickChatUserMessageEditPolicyTests.swift" \
  -o "${OUTPUT}"

"${OUTPUT}"
