#!/usr/bin/env bash

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP_DIRECTORY="$(mktemp -d "${TMPDIR:-/tmp}/super-dictate-text-inserter-tests.XXXXXX")"
OUTPUT="${TEMP_DIRECTORY}/dictate-text-inserter-tests"

trap 'rm -rf "${TEMP_DIRECTORY}"' EXIT

xcrun swiftc \
  -parse-as-library \
  -swift-version 5 \
  -default-isolation MainActor \
  -strict-concurrency=complete \
  -warn-concurrency \
  -warnings-as-errors \
  -enable-upcoming-feature DisableOutwardActorInference \
  -enable-upcoming-feature InferSendableFromCaptures \
  -enable-upcoming-feature GlobalActorIsolatedTypesUsability \
  -enable-upcoming-feature InferIsolatedConformances \
  -enable-upcoming-feature NonisolatedNonsendingByDefault \
  "${ROOT}/Super/DictateSyntheticEvent.swift" \
  "${ROOT}/Super/DictateClipboardCoordinator.swift" \
  "${ROOT}/Super/DictatePasteboardSnapshot.swift" \
  "${ROOT}/Super/DictateClipboardHelperSecurity.swift" \
  "${ROOT}/Super/DictateClipboardHelperTransport.swift" \
  "${ROOT}/Super/DictatePasteTargetChecker.swift" \
  "${ROOT}/Super/DictateClipboardRestoration.swift" \
  "${ROOT}/Super/DictateClipboardWriter.swift" \
  "${ROOT}/Tests/DictateClipboardWriterTests.swift" \
  -framework AppKit \
  -framework ApplicationServices \
  -framework Security \
  -o "${OUTPUT}"

codesign --force --sign - "${OUTPUT}"
"${OUTPUT}" "$@"
