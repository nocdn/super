#!/usr/bin/env bash

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP_DIRECTORY="$(mktemp -d "${TMPDIR:-/tmp}/super-dictate-audio-benchmark.XXXXXX")"
OUTPUT="${TEMP_DIRECTORY}/dictate-audio-benchmark"

trap 'rm -rf "${TEMP_DIRECTORY}"' EXIT

xcrun swiftc \
  -parse-as-library \
  -swift-version 5 \
  -O \
  -framework AVFoundation \
  -framework AudioToolbox \
  "${ROOT}/Super/DictateAudioProcessor.swift" \
  "${ROOT}/Tests/DictateAudioBenchmark.swift" \
  -o "${OUTPUT}"

"${OUTPUT}"
