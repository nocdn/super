#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SOURCES="${ROOT}/Shared/SharedUI/Sources/ScreenText"
TEMP_DIRECTORY="$(mktemp -d "${TMPDIR:-/tmp}/screen-text-tests.XXXXXX")"
trap 'rm -rf "${TEMP_DIRECTORY}"' EXIT

# The module's resources, as Swift Package Manager would bundle them.
mkdir "${TEMP_DIRECTORY}/ScreenText.bundle"
ln -s "${SOURCES}/Resources/ScreenText.model" "${TEMP_DIRECTORY}/ScreenText.bundle/ScreenText.model"
xcrun -sdk macosx metal -std=metal4.0 -mmacos-version-min=26.0 -Werror \
  "${SOURCES}/Kernels.metal" -o "${TEMP_DIRECTORY}/ScreenText.bundle/default.metallib" &

xcrun swiftc -parse-as-library -swift-version 6 -O -warnings-as-errors \
  -target arm64-apple-macos26.0 \
  -framework Vision -framework ImageIO -framework Metal \
  "${SOURCES}"/*.swift "${ROOT}/Tests/ScreenTextTests.swift" \
  -o "${TEMP_DIRECTORY}/screen-text-tests"
wait $!

# Vision is always a fake here: none of its models is loaded, built or cached.
SCREEN_TEXT_BUNDLE="${TEMP_DIRECTORY}/ScreenText.bundle" "${TEMP_DIRECTORY}/screen-text-tests"
