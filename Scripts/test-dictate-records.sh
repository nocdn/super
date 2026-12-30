#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP_DIRECTORY="$(mktemp -d "${TMPDIR:-/tmp}/super-dictate-record-tests.XXXXXX")"
trap 'rm -rf "${TEMP_DIRECTORY}"' EXIT

xcrun swiftc -parse-as-library -swift-version 6 -O \
  -module-name SharedUI -emit-module -emit-module-path "${TEMP_DIRECTORY}/SharedUI.swiftmodule" \
  -emit-library -static \
  "${ROOT}/Shared/SharedUI/Sources/SharedUI/TextRecognitionHelper.swift" \
  -o "${TEMP_DIRECTORY}/libSharedUI.a"

xcrun swiftc -parse-as-library -swift-version 5 -O \
  -I "${TEMP_DIRECTORY}" -L "${TEMP_DIRECTORY}" -lSharedUI \
  -framework AVFoundation -framework AppKit -framework ScreenCaptureKit -framework Vision \
  "${ROOT}/Super/DictateAudioProcessor.swift" \
  "${ROOT}/Super/DictateScreenContext.swift" \
  "${ROOT}/Super/DictateAccessibilityText.swift" \
  "${ROOT}/Super/DictateDictationRecord.swift" \
  "${ROOT}/Tests/DictateDictationRecordTests.swift" \
  -o "${TEMP_DIRECTORY}/dictate-record-tests"

"${TEMP_DIRECTORY}/dictate-record-tests"
