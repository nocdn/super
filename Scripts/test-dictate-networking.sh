#!/usr/bin/env bash

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP_DIRECTORY="$(mktemp -d "${TMPDIR:-/tmp}/super-dictate-networking-tests.XXXXXX")"
OUTPUT="${TEMP_DIRECTORY}/dictate-networking-tests"

trap 'rm -rf "${TEMP_DIRECTORY}"' EXIT

xcrun swiftc \
  -parse-as-library \
  -swift-version 5 \
  -framework Combine \
  -framework Security \
  -framework SwiftUI \
  "${ROOT}/Super/DictatePreferences.swift" \
  "${ROOT}/Super/SuperLog.swift" \
  "${ROOT}/Super/DictateTranscriptionClient.swift" \
  "${ROOT}/Tests/DictateNetworkingTests.swift" \
  -o "${OUTPUT}"

"${OUTPUT}"
