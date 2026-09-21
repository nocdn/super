#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUTPUT="$(mktemp -d "${TMPDIR:-/tmp}/snap-preview-rename.XXXXXX")"
trap 'rm -rf "${OUTPUT}"' EXIT

xcrun swiftc \
  "${ROOT}/snap/Models/PreviewSaveRequest.swift" \
  "${ROOT}/snap/Models/PreviewSaveProgress.swift" \
  "${ROOT}/../Shared/SharedUI/Sources/SharedUI/SharedShortcut.swift" \
  "${ROOT}/snap/Services/PreviewImageEncoder.swift" \
  "${ROOT}/snap/Services/MediaFileStore.swift" \
  "${ROOT}/snap/Overlay/PreviewRenameView.swift" \
  "${ROOT}/Tests/PreviewRenameTestShims.swift" \
  "${ROOT}/Tests/PreviewRenameTests.swift" \
  -o "${OUTPUT}/tests"
"${OUTPUT}/tests"
