#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP_DIRECTORY="$(mktemp -d "${TMPDIR:-/tmp}/super-dictate-record-tests.XXXXXX")"
trap 'rm -rf "${TEMP_DIRECTORY}"' EXIT

# Swift Package Manager would make this. Nothing is read from it here.
echo 'import Foundation; extension Bundle { static let module = Bundle.main }' >"${TEMP_DIRECTORY}/Module.swift"
xcrun swiftc -parse-as-library -swift-version 6 -O \
  -module-name ScreenText -emit-module -emit-module-path "${TEMP_DIRECTORY}/ScreenText.swiftmodule" \
  -emit-library -static \
  "${ROOT}/Shared/SharedUI/Sources/ScreenText"/*.swift "${TEMP_DIRECTORY}/Module.swift" \
  -o "${TEMP_DIRECTORY}/libScreenText.a"

xcrun swiftc -parse-as-library -swift-version 5 -O \
  -I "${TEMP_DIRECTORY}" -L "${TEMP_DIRECTORY}" -lScreenText \
  -framework AVFoundation -framework AppKit -framework ScreenCaptureKit -framework Vision \
  "${ROOT}/Super/DictateAudioProcessor.swift" \
  "${ROOT}/Super/DictateScreenContext.swift" \
  "${ROOT}/Super/DictateAccessibilityText.swift" \
  "${ROOT}/Super/DictateDictationRecord.swift" \
  "${ROOT}/Tests/DictateDictationRecordTests.swift" \
  -o "${TEMP_DIRECTORY}/dictate-record-tests"

"${TEMP_DIRECTORY}/dictate-record-tests"
