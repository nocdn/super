#!/usr/bin/env bash
# Kill running copies, build, install, reset permissions, and launch Super.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT"

BUNDLE_ID="bartoszbak.org.Super"
SCHEME="Super"
CONFIG="${CONFIG:-Debug}"
INSTALL_DIR="${INSTALL_DIR:-/Applications}"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
BUILD_ARGS=(
  -project "${ROOT}/Super.xcodeproj"
  -scheme "${SCHEME}"
  -configuration "${CONFIG}"
  -destination 'platform=macOS'
)
# A local run should not depend on a development certificate from another Mac.
SIGNING_ARGS=(
  CODE_SIGN_STYLE=Manual
  "CODE_SIGN_IDENTITY=-"
  "DEVELOPMENT_TEAM="
)

echo "==> Stopping previous Super instances..."
pkill -x Super 2>/dev/null || true
pkill -f "Super.app/Contents/MacOS/Super" 2>/dev/null || true

for _ in {1..20}; do
  if ! pgrep -x Super >/dev/null 2>&1; then
    break
  fi
  sleep 0.1
done

if pgrep -x Super >/dev/null 2>&1; then
  echo "error: an old Super process would not stop" >&2
  exit 1
fi

echo "==> Clean building ${CONFIG} with local ad-hoc signing..."
xcodebuild \
  "${BUILD_ARGS[@]}" \
  -quiet \
  clean build \
  "${SIGNING_ARGS[@]}"

echo "==> Locating built app..."
BUILT_APP="$(
  xcodebuild \
    "${BUILD_ARGS[@]}" \
    -showBuildSettings \
    "${SIGNING_ARGS[@]}" \
    2>/dev/null \
    | awk -F' = ' '/^ *TARGET_BUILD_DIR =/ { dir=$2 } /^ *FULL_PRODUCT_NAME =/ { name=$2 } END { print dir "/" name }'
)"

if [[ -z "${BUILT_APP}" || ! -d "${BUILT_APP}" ]]; then
  echo "error: built app not found at: ${BUILT_APP}" >&2
  exit 1
fi
codesign --verify --deep --strict "${BUILT_APP}"

if [[ ! -d "${INSTALL_DIR}" || ! -w "${INSTALL_DIR}" ]]; then
  echo "error: install directory is not writable: ${INSTALL_DIR}" >&2
  echo "Set INSTALL_DIR to another Applications directory and try again." >&2
  exit 1
fi

APP_NAME="${BUILT_APP##*/}"
if [[ "${APP_NAME}" != *.app ]]; then
  echo "error: unexpected build product: ${APP_NAME}" >&2
  exit 1
fi

INSTALLED_APP="${INSTALL_DIR}/${APP_NAME}"
STAGED_APP="${INSTALL_DIR}/.${APP_NAME%.app}.installing.$$.app"
cleanup() {
  rm -rf "${STAGED_APP}"
}
trap cleanup EXIT

echo "==> Installing ${INSTALLED_APP}..."
ditto "${BUILT_APP}" "${STAGED_APP}"
codesign --verify --deep --strict "${STAGED_APP}"
if [[ -d "${INSTALLED_APP}" ]]; then
  "${LSREGISTER}" -u "${INSTALLED_APP}" >/dev/null 2>&1 || true
  rm -rf "${INSTALLED_APP}"
fi
mv "${STAGED_APP}" "${INSTALLED_APP}"
trap - EXIT
codesign --verify --deep --strict "${INSTALLED_APP}"
"${LSREGISTER}" -f "${INSTALLED_APP}" >/dev/null

echo "==> Resetting TCC permissions for ${BUNDLE_ID}..."
tccutil reset ScreenCapture "${BUNDLE_ID}" 2>/dev/null || true
tccutil reset Accessibility "${BUNDLE_ID}" 2>/dev/null || true
tccutil reset ListenEvent "${BUNDLE_ID}" 2>/dev/null || true
tccutil reset All "${BUNDLE_ID}" 2>/dev/null || true

EXECUTABLE_NAME="$(
  plutil -extract CFBundleExecutable raw -o - "${INSTALLED_APP}/Contents/Info.plist"
)"
EXECUTABLE_PATH="${INSTALLED_APP}/Contents/MacOS/${EXECUTABLE_NAME}"

FINDER_SYNC_ID="bartoszbak.org.Super.FinderSync"
FINDER_SYNC_APPEX="${INSTALLED_APP}/Contents/PlugIns/SuperFinderSync.appex"
echo "==> Registering and enabling Finder Sync extension ${FINDER_SYNC_ID}..."
if [[ -d "${FINDER_SYNC_APPEX}" ]]; then
  pluginkit -a "${FINDER_SYNC_APPEX}" >/dev/null 2>&1 || true
fi
pluginkit -e use -i "${FINDER_SYNC_ID}" >/dev/null 2>&1 || true
# Nudge Finder so it reloads embedded extensions after install.
killall Finder >/dev/null 2>&1 || true

echo "==> Launching ${INSTALLED_APP}"
open -n "${INSTALLED_APP}"
for _ in {1..30}; do
  if pgrep -f -x "${EXECUTABLE_PATH}" >/dev/null 2>&1; then
    echo "==> Super is running from ${INSTALLED_APP}"
    echo "==> Grant Accessibility / Input Monitoring permission if prompted."
    echo "==> If context-menu items are missing, enable Super Finder under System Settings → Login Items & Extensions → Finder Extensions."
    exit 0
  fi
  sleep 0.1
done

echo "error: Super did not stay running from ${INSTALLED_APP}" >&2
exit 1
