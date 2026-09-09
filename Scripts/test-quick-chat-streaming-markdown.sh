#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP_DIRECTORY="$(mktemp -d "${TMPDIR:-/tmp}/super-streaming-markdown-tests.XXXXXX")"
trap 'rm -rf "${TEMP_DIRECTORY}"' EXIT

# Reuse the exact Textual version built for Super, without another package checkout.
PRODUCTS="$(xcodebuild -project "${ROOT}/Super.xcodeproj" -scheme Super \
  -configuration Debug -showBuildSettings -json \
  | plutil -extract 0.buildSettings.BUILT_PRODUCTS_DIR raw -o - -)"
for module in Textual SwiftUIMath ConcurrencyExtras; do
  if [[ ! -f "${PRODUCTS}/${module}.o" ]]; then
    printf 'Missing %s build product. Run ./run.sh first.\n' "${module}" >&2
    exit 1
  fi
done
test -d "${PRODUCTS}/textual_Textual.bundle"

xcrun swiftc \
  -parse-as-library -swift-version 5 -default-isolation MainActor \
  -I "${PRODUCTS}" \
  "${PRODUCTS}/Textual.o" \
  "${PRODUCTS}/SwiftUIMath.o" \
  "${PRODUCTS}/ConcurrencyExtras.o" \
  "${ROOT}/Super/QuickChat/QuickChatMarkdownParser.swift" \
  "${ROOT}/Tests/QuickChatStreamingMarkdownTests.swift" \
  -framework AppKit -framework SwiftUI \
  -o "${TEMP_DIRECTORY}/streaming-markdown-tests"

PACKAGE_RESOURCE_BUNDLE_PATH="${PRODUCTS}" "${TEMP_DIRECTORY}/streaming-markdown-tests"
