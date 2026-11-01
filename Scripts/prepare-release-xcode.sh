#!/usr/bin/env bash
# One-time interactive administrator setup; the runner itself never uses sudo.
set -euo pipefail
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
[[ -d "$DEVELOPER_DIR" ]] || { echo 'Install Xcode 27.2 first.' >&2; exit 1; }
[[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' /Applications/Xcode.app/Contents/Info.plist)" == 27.2 ]] || {
  echo 'The release workflow currently requires Xcode 27.2.' >&2
  exit 1
}
sudo -v
echo 'Selecting Xcode 27.2...'
sudo /usr/bin/xcode-select --switch "$DEVELOPER_DIR"
echo 'Accepting the Xcode license...'
echo 'If this is silent for a minute, press Control+C, open Xcode in Applications, and finish its first-run setup there. Then rerun this script.'
sudo /usr/bin/env "DEVELOPER_DIR=$DEVELOPER_DIR" /usr/bin/xcodebuild -license accept
echo 'Installing required Xcode system components...'
sudo /usr/bin/env "DEVELOPER_DIR=$DEVELOPER_DIR" /usr/bin/xcodebuild -runFirstLaunch
echo 'Installing the Metal compiler...'
/usr/bin/xcodebuild -downloadComponent MetalToolchain
printf '\nXcode and the Metal compiler are ready for non-root builds.\n'
