#!/usr/bin/env bash
# Kill running copies, build with a stable code-signing identity, install to a
# fixed path, clean up stale Launch Services registrations, and launch
# Ecosystem MCP.
#
# Keeping Team ID + bundle ID stable lets Calendar, Reminders, and Automation
# TCC grants survive rebuilds. Pass --reset only when a clean permission prompt
# is explicitly needed or System Settings is stuck on an old code identity.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT"

BUNDLE_ID="bartoszbak.org.EcosystemMCP"
SCHEME="EcosystemMCP"
CONFIG="${CONFIG:-Debug}"
INSTALL_DIR="${INSTALL_DIR:-/Applications}"
DEVELOPMENT_TEAM="${DEVELOPMENT_TEAM:-7CAU3XFRLQ}"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
IDENTITY_STATE_DIR="${HOME}/Library/Application Support/${BUNDLE_ID}"
IDENTITY_STATE_FILE="${IDENTITY_STATE_DIR}/dev-tcc-identity"
RESET_PERMISSIONS=0
RESET_REASON=""

usage() {
  cat <<'EOF'
Usage: ./run.sh [--reset]

  Build Ecosystem MCP, install it to /Applications (or $INSTALL_DIR), keep a
  stable signing identity for TCC, and launch the installed copy.

  --reset   Reset Calendar, Reminders, Automation, and other TCC grants for the
            app so the system permission prompts can be shown again.

Environment:
  CONFIG            Xcode configuration (default: Debug)
  INSTALL_DIR       Install directory (default: /Applications)
  DEVELOPMENT_TEAM  Apple Team ID (default: 7CAU3XFRLQ).
  ALLOW_ADHOC       Set to 1 to explicitly allow unstable ad-hoc signing when
                    no matching Apple identity is available (default: 0).
EOF
}

for arg in "$@"; do
  case "${arg}" in
    --reset)
      RESET_PERMISSIONS=1
      RESET_REASON="--reset"
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      echo "error: unknown argument: ${arg}" >&2
      echo "Try './run.sh --help'." >&2
      exit 1
      ;;
  esac
done

BUILD_ARGS=(
  -project "${ROOT}/EcosystemMCP.xcodeproj"
  -scheme "${SCHEME}"
  -configuration "${CONFIG}"
  -destination 'platform=macOS'
)

choose_signing_args() {
  local identities developer_id_hash
  identities="$(security find-identity -v -p codesigning 2>/dev/null || true)"

  developer_id_hash="$(
    printf '%s\n' "${identities}" | awk -v team="${DEVELOPMENT_TEAM}" '
      index($0, "Developer ID Application:") && index($0, "(" team ")") {
        print $2
        exit
      }
    '
  )"
  if [[ -n "${developer_id_hash}" ]]; then
    SIGNING_ARGS=(
      CODE_SIGN_STYLE=Manual
      "CODE_SIGN_IDENTITY=${developer_id_hash}"
      "DEVELOPMENT_TEAM=${DEVELOPMENT_TEAM}"
    )
    SIGNING_DESC="Developer ID Application / team ${DEVELOPMENT_TEAM}"
    EXPECTED_SIGNING_TEAM="${DEVELOPMENT_TEAM}"
    return
  fi

  if printf '%s\n' "${identities}" | grep -Eq "(Apple Development:|Mac Developer:|Apple Distribution:).*\\(${DEVELOPMENT_TEAM}\\)"; then
    SIGNING_ARGS=(
      CODE_SIGN_STYLE=Automatic
      "DEVELOPMENT_TEAM=${DEVELOPMENT_TEAM}"
    )
    SIGNING_DESC="Automatic / team ${DEVELOPMENT_TEAM}"
    EXPECTED_SIGNING_TEAM="${DEVELOPMENT_TEAM}"
    return
  fi

  if [[ "${ALLOW_ADHOC:-0}" != "1" ]]; then
    echo "error: no usable Apple signing identity found for team ${DEVELOPMENT_TEAM}" >&2
    echo "Install the matching identity, or explicitly set ALLOW_ADHOC=1 (TCC permissions will not persist)." >&2
    return 1
  fi

  SIGNING_ARGS=(CODE_SIGN_STYLE=Manual "CODE_SIGN_IDENTITY=-" "DEVELOPMENT_TEAM=")
  SIGNING_DESC="ad-hoc (explicitly allowed; TCC permissions will not persist)"
  EXPECTED_SIGNING_TEAM=""
}

verify_signing_team() {
  local item="$1"
  local actual_team
  [[ -z "${EXPECTED_SIGNING_TEAM}" ]] && return 0
  actual_team="$(codesign -dv --verbose=2 "${item}" 2>&1 | awk -F= '/^TeamIdentifier=/{print $2; exit}')"
  if [[ "${actual_team}" != "${EXPECTED_SIGNING_TEAM}" ]]; then
    echo "error: unexpected signing team for ${item}: ${actual_team:-none} (expected ${EXPECTED_SIGNING_TEAM})" >&2
    return 1
  fi
}

app_identity_fingerprint() {
  local app="$1"
  local team authority requirement
  team="$(codesign -dv --verbose=2 "${app}" 2>&1 | awk -F= '/^TeamIdentifier=/{print $2; exit}')"
  authority="$(codesign -dv --verbose=2 "${app}" 2>&1 | awk -F= '/^Authority=/{print $2; exit}')"
  requirement="$(codesign -d -r- "${app}" 2>&1 | awk '/designated =>/{print; exit}')"
  printf 'team=%s\nauthority=%s\nrequirement=%s\n' \
    "${team:-adhoc}" \
    "${authority:-adhoc}" \
    "${requirement:-unknown}"
}

maybe_flag_identity_change_reset() {
  local app="$1"
  local current previous
  current="$(app_identity_fingerprint "${app}")"

  if [[ ! -f "${IDENTITY_STATE_FILE}" ]]; then
    printf '%s' "${current}" >"${IDENTITY_STATE_FILE}.new"
    return 0
  fi

  previous="$(cat "${IDENTITY_STATE_FILE}")"
  if [[ "${previous}" != "${current}" ]]; then
    RESET_PERMISSIONS=1
    RESET_REASON="signing identity changed"
    echo "==> Signing identity changed since last install — TCC will be reset."
    echo "    previous:"
    echo "${previous}" | sed 's/^/      /'
    echo "    current:"
    echo "${current}" | sed 's/^/      /'
  fi

  printf '%s' "${current}" >"${IDENTITY_STATE_FILE}.new"
}

commit_identity_state() {
  mkdir -p "${IDENTITY_STATE_DIR}"
  if [[ -f "${IDENTITY_STATE_FILE}.new" ]]; then
    mv "${IDENTITY_STATE_FILE}.new" "${IDENTITY_STATE_FILE}"
  fi
}

unregister_stale_app_copies() {
  local keep_path="$1"
  local path
  local found=0

  echo "==> Unregistering stale ${BUNDLE_ID} copies (keeping ${keep_path})..."

  while IFS= read -r path; do
    [[ -z "${path}" ]] && continue
    if [[ "${path}" == "${keep_path}" ]]; then
      continue
    fi
    found=1
    echo "    -u ${path}"
    "${LSREGISTER}" -u "${path}" >/dev/null 2>&1 || true
  done < <(mdfind "kMDItemCFBundleIdentifier == '${BUNDLE_ID}'" 2>/dev/null || true)

  local candidate
  for candidate in \
    "${HOME}/Applications/Ecosystem MCP.app" \
    "${INSTALL_DIR}/EcosystemMCP.app"
  do
    if [[ -d "${candidate}" && "${candidate}" != "${keep_path}" ]]; then
      found=1
      echo "    -u ${candidate}"
      "${LSREGISTER}" -u "${candidate}" >/dev/null 2>&1 || true
    fi
  done

  if [[ "${found}" -eq 0 ]]; then
    echo "    (no other copies found)"
  fi
}

reset_tcc() {
  echo "==> Resetting TCC permissions for ${BUNDLE_ID} (${RESET_REASON})..."
  tccutil reset Calendar "${BUNDLE_ID}" 2>/dev/null || true
  tccutil reset Reminders "${BUNDLE_ID}" 2>/dev/null || true
  tccutil reset AppleEvents "${BUNDLE_ID}" 2>/dev/null || true
  tccutil reset All "${BUNDLE_ID}" 2>/dev/null || true

  if [[ -d "${INSTALLED_APP:-}" ]]; then
    "${LSREGISTER}" -u "${INSTALLED_APP}" >/dev/null 2>&1 || true
    "${LSREGISTER}" -f "${INSTALLED_APP}" >/dev/null 2>&1 || true
  fi
}

install_app() {
  local built="$1"
  local installed="$2"

  if [[ -d "${installed}" ]]; then
    echo "==> Updating in place: ${installed}"
    rsync -a --delete "${built}/" "${installed}/"
  else
    echo "==> Installing ${installed}"
    ditto "${built}" "${installed}"
  fi

  codesign --verify --deep --strict "${installed}"
}

choose_signing_args

echo "==> Stopping previous Ecosystem MCP instances..."
pkill -x "Ecosystem MCP" 2>/dev/null || true
pkill -x EcosystemMCP 2>/dev/null || true
pkill -f "Ecosystem MCP.app/Contents/MacOS/Ecosystem MCP" 2>/dev/null || true

for _ in {1..20}; do
  if ! pgrep -x "Ecosystem MCP" >/dev/null 2>&1 \
    && ! pgrep -x EcosystemMCP >/dev/null 2>&1; then
    break
  fi
  sleep 0.1
done

if pgrep -x "Ecosystem MCP" >/dev/null 2>&1 \
  || pgrep -x EcosystemMCP >/dev/null 2>&1; then
  echo "error: an old Ecosystem MCP process would not stop" >&2
  exit 1
fi

echo "==> Clean building ${CONFIG} with ${SIGNING_DESC}..."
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
verify_signing_team "${BUILT_APP}"
echo "==> codesign identity:"
codesign -dv --verbose=2 "${BUILT_APP}" 2>&1 | grep -E '^(Authority|TeamIdentifier|Identifier|Signature)=' || true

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
install_app "${BUILT_APP}" "${INSTALLED_APP}"

mkdir -p "${IDENTITY_STATE_DIR}"
maybe_flag_identity_change_reset "${INSTALLED_APP}"

unregister_stale_app_copies "${INSTALLED_APP}"
"${LSREGISTER}" -f "${INSTALLED_APP}" >/dev/null

if [[ "${RESET_PERMISSIONS}" -eq 1 ]]; then
  reset_tcc
else
  echo "==> Keeping existing TCC permissions (pass --reset only for a clean prompt)."
fi

commit_identity_state

EXECUTABLE_NAME="$(
  plutil -extract CFBundleExecutable raw -o - "${INSTALLED_APP}/Contents/Info.plist"
)"
EXECUTABLE_PATH="${INSTALLED_APP}/Contents/MacOS/${EXECUTABLE_NAME}"

echo "==> Launching ${INSTALLED_APP}"
# `open` hands this shell's environment to the app. T3 Code SIGKILLs anything
# carrying its agent session's marker, so launch with a clean one, like Finder.
env -i HOME="${HOME}" USER="$(id -un)" LOGNAME="$(id -un)" TMPDIR="${TMPDIR:-/tmp}" \
  PATH=/usr/bin:/bin:/usr/sbin:/sbin open -n "${INSTALLED_APP}"
for _ in {1..30}; do
  if pgrep -f -x "${EXECUTABLE_PATH}" >/dev/null 2>&1; then
    echo "==> Ecosystem MCP is running from ${INSTALLED_APP}"
    exit 0
  fi
  sleep 0.1
done

echo "error: Ecosystem MCP did not stay running from ${INSTALLED_APP}" >&2
exit 1
