#!/usr/bin/env bash

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUTPUT="${TMPDIR:-/tmp}/snap-finder-conversion-request-tests"

trap 'rm -f "${OUTPUT}"' EXIT

xcrun swiftc \
  "${ROOT}/SnapFinderExtension/FinderConversionMenuCatalog.swift" \
  "${ROOT}/snap/Services/FinderGIFConversionSettings.swift" \
  "${ROOT}/snap/Services/FinderConversionOptions.swift" \
  "${ROOT}/snap/Services/FinderConversionRequest.swift" \
  "${ROOT}/Tests/FinderConversionRequestTests.swift" \
  -o "${OUTPUT}"

"${OUTPUT}"
