#!/usr/bin/env bash

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP_DIRECTORY="$(mktemp -d "${TMPDIR:-/tmp}/snap-ocr-status-pill-tests.XXXXXX")"
MODULE_DIRECTORY="${TEMP_DIRECTORY}/modules"
HOME_DIRECTORY="${TEMP_DIRECTORY}/home"
OUTPUT="${TEMP_DIRECTORY}/ocr-status-pill-tests"

trap 'rm -rf "${TEMP_DIRECTORY}"' EXIT

ls "${TEMP_DIRECTORY}" >/dev/null
mkdir -p "${MODULE_DIRECTORY}" "${HOME_DIRECTORY}/Library/Preferences"
INFO_PLIST="${TEMP_DIRECTORY}/Info.plist"
plutil -create xml1 "${INFO_PLIST}"
plutil -insert CFBundleIdentifier -string "org.snap.ocr-status-pill-tests" "${INFO_PLIST}"
ls "${MODULE_DIRECTORY}" "${HOME_DIRECTORY}" "${INFO_PLIST}" >/dev/null

SHARED_UI_FLAGS=(
  -parse-as-library
  -swift-version 5
)

SNAP_FLAGS=(
  -parse-as-library
  -swift-version 5
  -default-isolation MainActor
)

xcrun swiftc \
  "${SHARED_UI_FLAGS[@]}" \
  -module-name SharedUI \
  -emit-module \
  -emit-module-path "${MODULE_DIRECTORY}/SharedUI.swiftmodule" \
  -emit-library \
  -o "${MODULE_DIRECTORY}/libSharedUI.dylib" \
  -Xlinker -install_name -Xlinker @rpath/libSharedUI.dylib \
  -framework AppKit \
  -framework QuartzCore \
  -framework CoreImage \
  "${ROOT}/../Shared/SharedUI/Sources/SharedUI/CursorFollowingPanel.swift"

xcrun swiftc \
  "${SNAP_FLAGS[@]}" \
  -I "${MODULE_DIRECTORY}" \
  -L "${MODULE_DIRECTORY}" \
  -lSharedUI \
  -Xlinker -rpath -Xlinker "${MODULE_DIRECTORY}" \
  -framework AppKit \
  -framework Combine \
  -framework QuartzCore \
  "${ROOT}/Tests/OCRStatusPillTestShims.swift" \
  "${ROOT}/snap/Services/SnapFonts.swift" \
  "${ROOT}/snap/Services/Motion.swift" \
  "${ROOT}/snap/Overlay/PillChrome.swift" \
  "${ROOT}/snap/Overlay/CursorStatusWindow.swift" \
  "${ROOT}/Tests/OCRStatusPillTests.swift" \
  -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "${INFO_PLIST}" \
  -o "${OUTPUT}"

HOME="${HOME_DIRECTORY}" \
CFFIXED_USER_HOME="${HOME_DIRECTORY}" \
"${OUTPUT}"
