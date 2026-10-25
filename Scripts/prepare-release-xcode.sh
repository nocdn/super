#!/usr/bin/env bash
# One-time interactive administrator setup; the runner itself never uses sudo.
set -euo pipefail
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
[[ -d "$DEVELOPER_DIR" ]] || { echo 'Install Xcode 27.1 first.' >&2; exit 1; }
[[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' /Applications/Xcode.app/Contents/Info.plist)" == 27.1 ]] || {
  echo 'The release workflow currently requires Xcode 27.1.' >&2
  exit 1
}
sudo -v
sudo /usr/bin/xcode-select --switch "$DEVELOPER_DIR"
sudo /usr/bin/env "DEVELOPER_DIR=$DEVELOPER_DIR" /usr/bin/xcodebuild -license accept
sudo /usr/bin/env "DEVELOPER_DIR=$DEVELOPER_DIR" /usr/bin/xcodebuild -runFirstLaunch
/usr/bin/xcodebuild -downloadComponent MetalToolchain
printf '\nXcode and the Metal compiler are ready for non-root builds.\n'
