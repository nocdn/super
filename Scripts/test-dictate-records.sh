#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP_DIRECTORY="$(mktemp -d "${TMPDIR:-/tmp}/super-dictate-record-tests.XXXXXX")"
trap 'rm -rf "${TEMP_DIRECTORY}"' EXIT

xcrun swiftc -parse-as-library -swift-version 5 -O \
  -framework AVFoundation -framework AppKit -framework ScreenCaptureKit -framework Vision \
  "${ROOT}/Super/DictateAudioProcessor.swift" \
  "${ROOT}/Super/DictateScreenContext.swift" \
  "${ROOT}/Super/DictateAccessibilityText.swift" \
  "${ROOT}/Super/DictateDictationRecord.swift" \
  "${ROOT}/Tests/DictateDictationRecordTests.swift" \
  -o "${TEMP_DIRECTORY}/dictate-record-tests"

"${TEMP_DIRECTORY}/dictate-record-tests"
