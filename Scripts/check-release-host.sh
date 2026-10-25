#!/usr/bin/env bash
set -euo pipefail

[[ "$(uname -s)" == Darwin && "$(uname -m)" == arm64 ]] || {
  echo 'Release builds require an Apple silicon Mac.' >&2
  exit 1
}
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
version="$(xcodebuild -version)"
[[ "$version" == $'Xcode 27.1\n'* ]] || {
  printf 'Install Xcode 27.1 at /Applications/Xcode.app. Found:\n%s\n' "$version" >&2
  exit 1
}
xcodebuild -checkFirstLaunchStatus
xcrun --sdk macosx --show-sdk-version
xcrun --sdk macosx metal --version
python3 --version
command -v gh >/dev/null || { echo 'Install GitHub CLI (brew install gh).' >&2; exit 1; }
printf '%s\n' "$version"
sw_vers
