#!/usr/bin/env bash
# CI builds only: never install an app, launch it, or change TCC permissions.
set -euo pipefail
ROOT="$(builtin cd "$(dirname "$0")/.." && pwd)"
APP="${1:?Usage: build-release.sh super|snap VERSION BUILD_NUMBER OUTPUT_DIR}"
VERSION="${2:?Missing version}"
BUILD_NUMBER="${3:?Missing build number}"
OUTPUT="${4:?Missing output directory}"
[[ "${VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo 'Invalid version' >&2; exit 1; }
[[ "${BUILD_NUMBER}" =~ ^[1-9][0-9]*$ ]] || { echo 'Invalid build number' >&2; exit 1; }
case "${APP}" in
  super) PROJECT="${ROOT}/Super.xcodeproj"; SCHEME=Super; BUNDLE=Super.app; ASSET=Super ;;
  snap) PROJECT="${ROOT}/Snap/snap.xcodeproj"; SCHEME=snap; BUNDLE='Snap Snap.app'; ASSET=Snap ;;
  *) echo 'Expected super or snap' >&2; exit 1 ;;
esac
mkdir -p "${OUTPUT}"
OUTPUT="$(builtin cd "${OUTPUT}" && pwd)"
DERIVED="${RELEASE_DERIVED_DATA:-${OUTPUT}/DerivedData-${APP}}"
BUILD_ARGS=(
  -project "${PROJECT}" -scheme "${SCHEME}" -configuration Release
  -destination 'generic/platform=macOS' -derivedDataPath "${DERIVED}"
  -quiet -jobs 2 ARCHS=arm64 ONLY_ACTIVE_ARCH=NO MACOSX_DEPLOYMENT_TARGET=26.0
  "MARKETING_VERSION=${VERSION}" "CURRENT_PROJECT_VERSION=${BUILD_NUMBER}"
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM=
  CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO
)
if [[ "${APP}" == super ]]; then
  BUILD_ARGS+=(-onlyUsePackageVersionsFromResolvedFile -skipPackageUpdates)
  if [[ -n "${SPM_CACHE_DIR:-}" ]]; then
    BUILD_ARGS+=(-clonedSourcePackagesDirPath "${SPM_CACHE_DIR}")
  fi
fi
xcodebuild "${BUILD_ARGS[@]}" build
BUILT_APP="${DERIVED}/Build/Products/Release/${BUNDLE}"
test -d "${BUILT_APP}"
python3 - "${BUILT_APP}" "${VERSION}" "${BUILD_NUMBER}" <<'PY'
import os, plistlib, subprocess, sys
from pathlib import Path
app = Path(sys.argv[1])
info = plistlib.loads((app / 'Contents/Info.plist').read_bytes())
for bundle in [app, *app.glob('Contents/PlugIns/*.appex')]:
    metadata = plistlib.loads((bundle / 'Contents/Info.plist').read_bytes())
    for key, value in {'CFBundleShortVersionString': sys.argv[2], 'CFBundleVersion': sys.argv[3], 'LSMinimumSystemVersion': '26.0'}.items():
        if metadata.get(key) != value:
            raise SystemExit(f'{bundle.name}: wrong {key}: {metadata.get(key)!r}, expected {value!r}')
executable = app / 'Contents/MacOS' / info['CFBundleExecutable']
if not os.access(executable, os.X_OK):
    raise SystemExit('App executable is not executable')
if subprocess.check_output(['lipo', '-archs', str(executable)], text=True).strip() != 'arm64':
    raise SystemExit('Expected an Apple silicon app')
PY
codesign --verify --deep --strict "${BUILT_APP}"
if [[ "${APP}" == super ]]; then
  test -f "${BUILT_APP}/Contents/Resources/QuickChatWeb/index.html"
  test -x "${BUILT_APP}/Contents/MacOS/SuperPrivilegedHelper"
  test -f "${BUILT_APP}/Contents/Library/LaunchDaemons/bartoszbak.org.Super.PrivilegedHelper.plist"
  test -d "${BUILT_APP}/Contents/PlugIns/SuperFinderSync.appex"
else
  test -d "${BUILT_APP}/Contents/PlugIns/SnapFinderExtension.appex"
fi
mkdir -p "${OUTPUT}/packages"
ditto -c -k --sequesterRsrc --keepParent "${BUILT_APP}" "${OUTPUT}/packages/${ASSET}-${VERSION}-macOS-arm64.zip"
