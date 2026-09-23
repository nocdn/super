#!/usr/bin/env bash

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUTPUT="${TMPDIR:-/tmp}/super-transform-menu-tests"

trap 'rm -f "${OUTPUT}"' EXIT

xcrun swiftc \
  -parse-as-library \
  -swift-version 5 \
  "${ROOT}/Super/TransformMenuTransforms.swift" \
  "${ROOT}/Tests/TransformMenuTests.swift" \
  -o "${OUTPUT}"

"${OUTPUT}"
