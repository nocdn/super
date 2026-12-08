#!/usr/bin/env bash

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP_DIRECTORY="$(mktemp -d "${TMPDIR:-/tmp}/super-dictate-cohere-chunks-tests.XXXXXX")"
OUTPUT="${TEMP_DIRECTORY}/dictate-cohere-chunks-tests"

trap 'rm -rf "${TEMP_DIRECTORY}"' EXIT

xcrun swiftc \
  -parse-as-library \
  -swift-version 5 \
  -strict-concurrency=complete \
  -framework AVFoundation \
  "${ROOT}/Super/DictateAudioProcessor.swift" \
  "${ROOT}/Super/DictateLocalChunkedTranscription.swift" \
  "${ROOT}/Super/DictateCohereChunkedSession.swift" \
  "${ROOT}/Tests/DictateCohereChunkedSessionTests.swift" \
  -o "${OUTPUT}"

"${OUTPUT}"
