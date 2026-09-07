#!/usr/bin/env bash

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUTPUT="${TMPDIR:-/tmp}/snap-finder-image-conversion-tests"

trap 'rm -f "${OUTPUT}"' EXIT

xcrun swiftc \
  -swift-version 6 \
  -strict-concurrency=complete -warnings-as-errors \
  "${ROOT}/snap/Services/FinderImageConversionService.swift" \
  "${ROOT}/Tests/FinderImageConversionTests.swift" \
  -o "${OUTPUT}"

"${OUTPUT}"
