#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP_DIRECTORY="$(mktemp -d "${TMPDIR:-/tmp}/super-picker-tests.XXXXXX")"
trap 'rm -rf "${TEMP_DIRECTORY}"' EXIT

xcrun swiftc \
  -parse-as-library \
  -swift-version 6 \
  -strict-concurrency=complete -warnings-as-errors \
  -framework AppKit \
  -framework SwiftUI \
  "${ROOT}/Shared/SharedUI/Sources/SharedUI/StableMenuPicker.swift" \
  "${ROOT}/Shared/SharedUI/Sources/SharedUI/SettingLabel.swift" \
  "${ROOT}/Shared/SharedUI/Sources/SharedUI/SettingsMenuRow.swift" \
  "${ROOT}/Tests/QuickChatPickerTests.swift" \
  -o "${TEMP_DIRECTORY}/picker-tests"

"${TEMP_DIRECTORY}/picker-tests"
