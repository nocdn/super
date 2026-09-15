#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEST_DIR="$(mktemp -d "${TMPDIR:-/tmp}/super-fan-tests.XXXXXX")"
trap 'rm -rf "${TEST_DIR}"' EXIT

# Standalone fake SMC tests: no app preferences, Keychain, network, root, or
# connections to the installed privileged helper or the real fan controller.
xcrun swiftc -swift-version 6 -warnings-as-errors \
  "${REPO_ROOT}/SuperPrivilegedShared/SMCConnection.swift" \
  "${REPO_ROOT}/SuperPrivilegedShared/SMCFanHardware.swift" \
  "${REPO_ROOT}/SuperPrivilegedHelper/PrivilegedHoldLease.swift" \
  "${REPO_ROOT}/Tests/MaxFanSpeedSafetyTests.swift" \
  -framework IOKit \
  -o "${TEST_DIR}/fan-safety-tests"

"${TEST_DIR}/fan-safety-tests"
