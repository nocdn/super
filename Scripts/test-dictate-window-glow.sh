#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP_DIRECTORY="$(mktemp -d "${TMPDIR:-/tmp}/super-dictate-window-glow-tests.XXXXXX")"
trap 'rm -rf "${TEMP_DIRECTORY}"' EXIT

xcrun swiftc -parse-as-library -swift-version 5 \
  "${ROOT}/Super/DictateWindowGlowRenderer.swift" \
  "${ROOT}/Tests/DictateWindowGlowTests.swift" \
  -o "${TEMP_DIRECTORY}/tests"
"${TEMP_DIRECTORY}/tests"
