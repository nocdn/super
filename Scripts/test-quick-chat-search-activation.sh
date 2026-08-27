#!/usr/bin/env bash

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUTPUT="${TMPDIR:-/tmp}/super-quick-chat-search-activation-tests"

trap 'rm -f "${OUTPUT}"' EXIT

xcrun swiftc \
  -parse-as-library \
  -swift-version 5 \
  "${ROOT}/Super/QuickChat/QuickChatSearchActivation.swift" \
  "${ROOT}/Tests/QuickChatSearchActivationTests.swift" \
  -o "${OUTPUT}"

"${OUTPUT}"
