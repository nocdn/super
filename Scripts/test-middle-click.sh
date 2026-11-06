#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP_DIRECTORY="$(mktemp -d "${TMPDIR:-/tmp}/super-middle-click-tests.XXXXXX")"
trap 'rm -rf "${TEMP_DIRECTORY}"' EXIT

xcrun swiftc \
  "${ROOT}/Super/MiddleClickContactFilter.swift" \
  "${ROOT}/Super/MiddleClickController.swift" \
  "${ROOT}/Super/TrackpadMultitouch.swift" \
  "${ROOT}/Tests/MiddleClickContactFilterTests.swift" \
  -framework AppKit \
  -framework ApplicationServices \
  -o "${TEMP_DIRECTORY}/tests"

"${TEMP_DIRECTORY}/tests"
