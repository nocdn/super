#!/usr/bin/env bash

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUTPUT="${TMPDIR:-/tmp}/super-no-sleep-timer-duration-tests"

trap 'rm -f "${OUTPUT}"' EXIT

xcrun swiftc \
  "${ROOT}/Super/NoSleepTimerDuration.swift" \
  "${ROOT}/Tests/NoSleepTimerDurationTests.swift" \
  -o "${OUTPUT}"

"${OUTPUT}"
