#!/usr/bin/env bash

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP_DIRECTORY="$(mktemp -d "${TMPDIR:-/tmp}/snap-last-area-capture-tests.XXXXXX")"
MODULE_DIRECTORY="${TEMP_DIRECTORY}/modules"
OUTPUT="${TEMP_DIRECTORY}/last-area-capture-tests"

trap 'rm -rf "${TEMP_DIRECTORY}"' EXIT
mkdir -p "${MODULE_DIRECTORY}"

xcrun swiftc \
  -parse-as-library \
  -swift-version 5 \
  -module-name SharedUI \
  -emit-module \
  -emit-module-path "${MODULE_DIRECTORY}/SharedUI.swiftmodule" \
  -emit-library \
  -o "${MODULE_DIRECTORY}/libSharedUI.dylib" \
  -Xlinker -install_name -Xlinker @rpath/libSharedUI.dylib \
  "${ROOT}/../Shared/SharedUI/Sources/SharedUI/SharedShortcut.swift"

xcrun swiftc \
  -parse-as-library \
  -swift-version 5 \
  -default-isolation MainActor \
  -strict-concurrency=complete \
  -warn-concurrency \
  -warnings-as-errors \
  -I "${MODULE_DIRECTORY}" \
  -L "${MODULE_DIRECTORY}" \
  -lSharedUI \
  -Xlinker -rpath -Xlinker "${MODULE_DIRECTORY}" \
  "${ROOT}/snap/Models/AppShortcut.swift" \
  "${ROOT}/snap/Models/LastAreaCapture.swift" \
  "${ROOT}/Tests/LastAreaCaptureTests.swift" \
  -o "${OUTPUT}"

"${OUTPUT}"
