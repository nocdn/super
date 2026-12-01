#!/usr/bin/env bash

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP_DIRECTORY="$(mktemp -d "${TMPDIR:-/tmp}/super-dictate-wav-pieces-tests.XXXXXX")"
OUTPUT="${TEMP_DIRECTORY}/dictate-wav-pieces-tests"

trap 'rm -rf "${TEMP_DIRECTORY}"' EXIT

xcrun swiftc \
  -parse-as-library \
  -swift-version 5 \
  "${ROOT}/Super/DictateWAVPieces.swift" \
  "${ROOT}/Tests/DictateWAVPiecesTests.swift" \
  -o "${OUTPUT}"

"${OUTPUT}"
