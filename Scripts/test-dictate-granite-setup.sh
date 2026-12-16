#!/usr/bin/env bash
set -euo pipefail
ROOT="$(builtin cd "$(dirname "$0")/.." && pwd)"
TEMP_DIRECTORY="$(mktemp -d "${TMPDIR:-/tmp}/super-granite-setup-tests.XXXXXX")"
trap 'rm -rf "$TEMP_DIRECTORY"' EXIT
xcrun swiftc -parse-as-library -swift-version 5 -strict-concurrency=complete \
  -warnings-as-errors \
  "$ROOT/Super/DictateGraniteProcess.swift" \
  "$ROOT/Super/DictateGraniteSetup.swift" \
  "$ROOT/Super/DictateWorkerDeadline.swift" \
  "$ROOT/Tests/DictateGraniteSetupTests.swift" \
  -o "$TEMP_DIRECTORY/tests"
"$TEMP_DIRECTORY/tests"
