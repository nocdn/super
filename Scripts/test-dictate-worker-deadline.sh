#!/usr/bin/env bash

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP_DIRECTORY="$(mktemp -d "${TMPDIR:-/tmp}/super-dictate-worker-deadline-tests.XXXXXX")"
OUTPUT="${TEMP_DIRECTORY}/dictate-worker-deadline-tests"

trap 'rm -rf "${TEMP_DIRECTORY}"' EXIT

xcrun swiftc \
  -parse-as-library \
  -swift-version 5 \
  -strict-concurrency=complete \
  "${ROOT}/Super/DictateWorkerDeadline.swift" \
  "${ROOT}/Super/DictateCohereProcess.swift" \
  "${ROOT}/Tests/DictateWorkerDeadlineTests.swift" \
  -o "${OUTPUT}"

"${OUTPUT}"
