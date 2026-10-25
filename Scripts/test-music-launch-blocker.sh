#!/usr/bin/env bash

set -euo pipefail

ROOT="$(builtin cd "$(dirname "$0")/.." && pwd)"
TEST_DIR="$(mktemp -d "${TMPDIR:-/tmp}/super-music-launch-blocker-tests.XXXXXX")"
trap 'rm -rf "${TEST_DIR}"' EXIT

xcrun swiftc \
  "${ROOT}/Super/MusicLaunchBlockerController.swift" \
  "${ROOT}/Tests/MusicLaunchBlockerTests.swift" \
  -framework AppKit \
  -o "${TEST_DIR}/tests"

"${TEST_DIR}/tests"
