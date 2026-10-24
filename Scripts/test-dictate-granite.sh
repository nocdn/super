#!/usr/bin/env bash
set -euo pipefail
ROOT="$(builtin cd "$(dirname "$0")/.." && pwd)"
TEMP_DIRECTORY="$(mktemp -d "${TMPDIR:-/tmp}/super-dictate-granite-tests.XXXXXX")"
trap 'rm -rf "$TEMP_DIRECTORY"' EXIT
xcrun swiftc -parse-as-library -swift-version 5 -strict-concurrency=complete \
  -warnings-as-errors -framework AVFoundation \
  "$ROOT/Super/DictateAudioProcessor.swift" \
  "$ROOT/Super/DictateLocalChunkedTranscription.swift" \
  "$ROOT/Super/DictateGraniteProcess.swift" \
  "$ROOT/Super/DictateGraniteStream.swift" \
  "$ROOT/Tests/DictateGraniteIntegrationTests.swift" \
  -o "$TEMP_DIRECTORY/tests"
"$TEMP_DIRECTORY/tests" "$@"
