#!/usr/bin/env bash
set -euo pipefail

[[ "$(uname -s)" == Darwin && "$(uname -m)" == arm64 ]] || {
  echo 'Release builds require an Apple silicon Mac.' >&2
  exit 1
}
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
version="$(xcodebuild -version)"
[[ "$version" == $'Xcode 27.2\n'* ]] || {
  printf 'Install Xcode 27.2 at /Applications/Xcode.app. Found:\n%s\n' "$version" >&2
  exit 1
}
if ! xcodebuild -checkFirstLaunchStatus; then
  echo 'Finish Xcode setup: sudo env DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild -runFirstLaunch' >&2
  exit 1
fi
xcrun --sdk macosx --show-sdk-version
if ! xcrun --sdk macosx metal --version; then
  echo 'Install the matching Metal compiler: xcodebuild -downloadComponent MetalToolchain' >&2
  exit 1
fi
python3 --version
command -v gh >/dev/null || { echo 'Install GitHub CLI (brew install gh).' >&2; exit 1; }
printf '%s\n' "$version"
sw_vers
