#!/usr/bin/env bash

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP_DIRECTORY="$(mktemp -d "${TMPDIR:-/tmp}/snap-ocr-helper-tests.XXXXXX")"
OUTPUT="${TEMP_DIRECTORY}/ocr-helper-tests"

trap 'rm -rf "${TEMP_DIRECTORY}"' EXIT

xcrun swiftc \
  -parse-as-library \
  -swift-version 6 \
  -warnings-as-errors \
  -module-name SharedUI \
  -emit-module \
  -emit-module-path "${TEMP_DIRECTORY}/SharedUI.swiftmodule" \
  -emit-library -static \
  -module-cache-path "${TEMP_DIRECTORY}/module-cache" \
  "${ROOT}/../Shared/SharedUI/Sources/SharedUI/TextRecognitionHelper.swift" \
  -o "${TEMP_DIRECTORY}/libSharedUI.a"

xcrun swiftc \
  -parse-as-library \
  -swift-version 5 \
  -default-isolation MainActor \
  -strict-concurrency=complete \
  -warnings-as-errors \
  -enable-upcoming-feature DisableOutwardActorInference \
  -enable-upcoming-feature InferSendableFromCaptures \
  -enable-upcoming-feature GlobalActorIsolatedTypesUsability \
  -enable-upcoming-feature InferIsolatedConformances \
  -enable-upcoming-feature NonisolatedNonsendingByDefault \
  -enable-upcoming-feature MemberImportVisibility \
  -I "${TEMP_DIRECTORY}" \
  -L "${TEMP_DIRECTORY}" \
  -lSharedUI \
  -framework Vision \
  -framework ImageIO \
  -module-cache-path "${TEMP_DIRECTORY}/module-cache" \
  "${ROOT}/snap/Services/LocalTextRecognizer.swift" \
  "${ROOT}/Tests/OCRHelperTests.swift" \
  -o "${OUTPUT}"

# The recogniser is a fake: no Vision model is loaded, built or cached.
"${OUTPUT}"
