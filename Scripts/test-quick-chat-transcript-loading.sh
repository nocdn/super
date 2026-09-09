#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP_DIRECTORY="$(mktemp -d "${TMPDIR:-/tmp}/super-transcript-loading-tests.XXXXXX")"
cleanup() {
  if [[ "${BUNDLE_ID:-}" == org.super.transcript-tests.* ]]; then
    rm -rf "${HOME}/Library/Application Support/${BUNDLE_ID}"
    rm -f "${HOME}/Library/Preferences/${BUNDLE_ID}.plist"
  fi
  rm -rf "${TEMP_DIRECTORY}"
}
trap cleanup EXIT

# Build Super with ./run.sh first; never replace its signed products from a test.
PRODUCTS="$(xcodebuild -project "${ROOT}/Super.xcodeproj" -scheme Super \
  -configuration Debug -showBuildSettings -json \
  | plutil -extract 0.buildSettings.BUILT_PRODUCTS_DIR raw -o - -)"
DYLIB="${PRODUCTS}/Super.app/Contents/MacOS/Super.debug.dylib"
if [[ ! -f "${DYLIB}" || ! -d "${PRODUCTS}/textual_Textual.bundle" ]]; then
  printf 'Missing Debug build products. Run ./run.sh first.\n' >&2
  exit 1
fi

BUNDLE_ID="org.super.transcript-tests.$(uuidgen | tr '[:upper:]' '[:lower:]' | tr -d '-')"
APP="${TEMP_DIRECTORY}/QuickChatTranscriptLoadingTests.app"
CONTENTS="${APP}/Contents"
mkdir -p "${CONTENTS}/MacOS" "${CONTENTS}/Resources"
INFO="${CONTENTS}/Info.plist"
plutil -create xml1 "${INFO}"
plutil -insert CFBundleIdentifier -string "${BUNDLE_ID}" "${INFO}"
plutil -insert CFBundleName -string "QuickChatTranscriptLoadingTests" "${INFO}"
plutil -insert CFBundleExecutable -string "QuickChatTranscriptLoadingTests" "${INFO}"
plutil -insert CFBundlePackageType -string "APPL" "${INFO}"
plutil -insert LSUIElement -bool true "${INFO}"
ln -sfn "${PRODUCTS}/textual_Textual.bundle" "${CONTENTS}/Resources/textual_Textual.bundle"
ln -sfn "${PRODUCTS}/swiftui-math_SwiftUIMath.bundle" "${CONTENTS}/Resources/swiftui-math_SwiftUIMath.bundle"
ln -sfn "${PRODUCTS}/Super.app/Contents/Resources/QuickChatWeb" "${CONTENTS}/Resources/QuickChatWeb"

xcrun clang -dynamiclib "${ROOT}/Tests/QuickChatTestKeychain.c" \
  -framework Security -o "${TEMP_DIRECTORY}/empty-keychain.dylib"

xcrun swiftc \
  -parse-as-library -swift-version 5 -default-isolation MainActor \
  -I "${PRODUCTS}" \
  -Xlinker -rpath -Xlinker "${PRODUCTS}/Super.app/Contents/MacOS" \
  -Xlinker -rpath -Xlinker "${PRODUCTS}" \
  "${DYLIB}" "${ROOT}/Tests/QuickChatTranscriptLoadingTests.swift" \
  "${ROOT}/Tests/QuickChatWebViewTests.swift" \
  -framework AppKit -framework SwiftUI -framework WebKit \
  -o "${CONTENTS}/MacOS/QuickChatTranscriptLoadingTests"

# Optional: --history-file <path> --conversation-id <id> (forwarded; never hardcoded).
DYLD_INSERT_LIBRARIES="${TEMP_DIRECTORY}/empty-keychain.dylib" \
SUPER_QUICK_CHAT_TEST_LOG="${TEMP_DIRECTORY}/runtime.log" \
PACKAGE_RESOURCE_BUNDLE_PATH="${PRODUCTS}" DYLD_FRAMEWORK_PATH="${PRODUCTS}" \
  "${CONTENTS}/MacOS/QuickChatTranscriptLoadingTests" "$@"
