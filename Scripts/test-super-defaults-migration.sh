#!/usr/bin/env bash

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP_DIRECTORY="$(mktemp -d "${TMPDIR:-/tmp}/super-defaults-migration-tests.XXXXXX")"
OUTPUT="${TEMP_DIRECTORY}/super-defaults-migration-tests"

trap 'rm -rf "${TEMP_DIRECTORY}"' EXIT

xcrun swiftc \
  -parse-as-library \
  -swift-version 5 \
  "${ROOT}/Super/SuperDefaultsMigration.swift" \
  "${ROOT}/Tests/SuperDefaultsMigrationTests.swift" \
  -o "${OUTPUT}"

# Keep the test's preferences out of the real home folder.
mkdir -p "${TEMP_DIRECTORY}/home/Library/Preferences"
HOME="${TEMP_DIRECTORY}/home" CFFIXED_USER_HOME="${TEMP_DIRECTORY}/home" "${OUTPUT}"
