#!/usr/bin/env bash

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP_DIRECTORY="$(mktemp -d "${TMPDIR:-/tmp}/super-dictate-bottom-waveform-tests.XXXXXX")"
OUTPUT="${TEMP_DIRECTORY}/dictate-bottom-waveform-tests"

trap 'rm -rf "${TEMP_DIRECTORY}"' EXIT

xcrun swiftc \
  -parse-as-library \
  -swift-version 5 \
  "${ROOT}/Super/DictateBottomWaveform.swift" \
  "${ROOT}/Tests/DictateBottomWaveformTests.swift" \
  -o "${OUTPUT}"

"${OUTPUT}"
