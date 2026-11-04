#!/usr/bin/env bash

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP_DIRECTORY="$(mktemp -d "${TMPDIR:-/tmp}/super-dictate-audio-tests.XXXXXX")"
OUTPUT="${TEMP_DIRECTORY}/dictate-audio-processor-tests"

trap 'rm -rf "${TEMP_DIRECTORY}"' EXIT

xcrun swiftc \
  -parse-as-library \
  -swift-version 5 \
  -strict-concurrency=complete \
  -warn-concurrency \
  -warnings-as-errors \
  -framework AVFoundation \
  -framework AudioToolbox \
  "${ROOT}/Super/DictateAudioProcessor.swift" \
  "${ROOT}/Super/DictateAudioRecovery.swift" \
  "${ROOT}/Tests/DictateAudioProcessorTests.swift" \
  -o "${OUTPUT}"

"${OUTPUT}"
