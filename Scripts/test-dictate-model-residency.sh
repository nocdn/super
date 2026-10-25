#!/usr/bin/env bash
set -euo pipefail
ROOT="$(builtin cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/super-model-residency.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
xcrun swiftc -parse-as-library -swift-version 5 -strict-concurrency=complete -warnings-as-errors \
    "$ROOT/Super/DictateLocalModelResidency.swift" \
    "$ROOT/Tests/DictateLocalModelResidencyTests.swift" \
    -o "$WORK/tests"
"$WORK/tests"
