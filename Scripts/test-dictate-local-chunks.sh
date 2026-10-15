#!/usr/bin/env bash

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP_DIRECTORY="$(mktemp -d "${TMPDIR:-/tmp}/super-dictate-local-chunks-tests.XXXXXX")"
OUTPUT="${TEMP_DIRECTORY}/dictate-local-chunks-tests"

trap 'rm -rf "${TEMP_DIRECTORY}"' EXIT

xcrun swiftc \
  -parse-as-library \
  -swift-version 5 \
  -strict-concurrency=complete \
  -framework AVFoundation \
  "${ROOT}/Super/DictateAudioProcessor.swift" \
  "${ROOT}/Super/DictateLocalChunkedTranscription.swift" \
  "${ROOT}/Tests/DictateLocalChunkedTranscriptionTests.swift" \
  -o "${OUTPUT}"

"${OUTPUT}"
