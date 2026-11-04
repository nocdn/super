#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/super-microphone-tests.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# Pure configuration checks; no microphone, preferences, Keychain or network.
xcrun swiftc -parse-as-library -swift-version 5 -warnings-as-errors \
  "$ROOT/SuperMicrophone/MicrophoneConfigurationRecovery.swift" \
  "$ROOT/Tests/MicrophoneConfigurationRecoveryTests.swift" \
  -framework AVFoundation -framework CoreAudio -o "$WORK/checks"
"$WORK/checks"

# Exercise the real subprocess transport with a fake microphone process.
xcrun swiftc -parse-as-library -swift-version 5 \
  "$ROOT/Super/DictateMicrophoneHelper.swift" \
  "$ROOT/Super/SuperLog.swift" \
  "$ROOT/Tests/DictateMicrophoneHelperTests.swift" \
  -o "$WORK/transport-checks"
"$WORK/transport-checks"
