#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP_DIRECTORY="$(mktemp -d "${TMPDIR:-/tmp}/super-picker-tests.XXXXXX")"
trap 'rm -rf "${TEMP_DIRECTORY}"' EXIT

xcrun swiftc \
  -parse-as-library \
  -swift-version 5 \
  -default-isolation MainActor \
  -framework AppKit \
  -framework SwiftUI \
  "${ROOT}/Super/QuickChat/QuickChatPicker.swift" \
  "${ROOT}/Tests/QuickChatPickerTests.swift" \
  -o "${TEMP_DIRECTORY}/picker-tests"

"${TEMP_DIRECTORY}/picker-tests"
