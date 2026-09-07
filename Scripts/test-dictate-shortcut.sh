#!/usr/bin/env bash

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUTPUT="${TMPDIR:-/tmp}/super-dictate-shortcut-tests"

trap 'rm -f "${OUTPUT}"' EXIT

xcrun swiftc \
  "${ROOT}/Super/DictateShortcut.swift" \
  "${ROOT}/Super/DictateShortcutPreferences.swift" \
  "${ROOT}/Tests/DictateShortcutTests.swift" \
  -framework AppKit \
  -framework Carbon \
  -framework Combine \
  -o "${OUTPUT}"

"${OUTPUT}"
