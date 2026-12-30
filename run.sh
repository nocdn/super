#!/usr/bin/env bash
# Kill running copies, build with a stable code-signing identity, install to a
# fixed path, clean up stale Launch Services registrations, and launch Super.
#
# TCC grants stick across rebuilds when Team ID + designated requirement stay
# the same. We only wipe TCC when:
#   ./run.sh --reset
# or the signing identity changed vs the last successful install (e.g. ad-hoc →
# Apple Development), which otherwise leaves System Settings showing Super as
# "enabled" for a dead code identity while the live binary still cannot use
# Accessibility / Input Monitoring / etc.
#
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT"

BUNDLE_ID="bartoszbak.org.Super"
FINDER_EXTENSION_ID="bartoszbak.org.Super.FinderSync"
FINDER_EXTENSION_NAME="SuperFinderSync.appex"
SCHEME="Super"
CONFIG="${CONFIG:-Debug}"
INSTALL_DIR="${INSTALL_DIR:-/Applications}"
# Matches Super.xcodeproj DEVELOPMENT_TEAM — stable Team ID keeps TCC grants.
DEVELOPMENT_TEAM="${DEVELOPMENT_TEAM:-7CAU3XFRLQ}"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
IDENTITY_STATE_DIR="${HOME}/Library/Application Support/${BUNDLE_ID}"
IDENTITY_STATE_FILE="${IDENTITY_STATE_DIR}/dev-tcc-identity"
ACTIVE_DICTATION_FILE="${IDENTITY_STATE_DIR}/active-dictation.json"
WAIT_FOR_DICTATION="${WAIT_FOR_DICTATION:-1}"
RESET_PERMISSIONS=0
RESET_REASON=""
RESET_PRIVILEGED_HELPER=0

usage() {
  cat <<'EOF'
Usage: ./run.sh [super|snap|ecosystem|both|all] [--reset]

  Build Super (default), Snap, Ecosystem MCP, Super + Snap (both), or all three.
  Super installs to /Applications with a stable Team ID so TCC grants stick.
  Snap uses Snap/run.sh and Ecosystem MCP uses EcosystemMCP/run.sh.

  --reset   Wipe TCC permissions for the app and Finder Sync extension
            (Accessibility, Input Monitoring, Screen Recording, etc.) and
            unregister the privileged helper so install prompts appear again.
            TCC reset also runs automatically when the code-signing identity
            changes between installs.

Environment:
  CONFIG            Xcode configuration (default: Debug)
  OPTIMIZE          Set to 0 to build Debug without optimization, for
                    debugging (default: 1, optimized like Release).
  INSTALL_DIR       Install directory (default: /Applications)
  DEVELOPMENT_TEAM  Apple Team ID (default: 7CAU3XFRLQ).
  ALLOW_ADHOC       Set to 1 to explicitly allow unstable ad-hoc signing when
                    no matching Apple identity is available (default: 0).
  WAIT_FOR_DICTATION
                    Set to 0 to stop Super immediately without waiting for an
                    in-progress dictation to finish (default: 1).
EOF
}

for arg in "$@"; do
  case "${arg}" in
    super)
      ;;
    snap)
      exec "${ROOT}/Snap/run.sh" "${@:2}"
      ;;
    ecosystem)
      exec "${ROOT}/EcosystemMCP/run.sh" "${@:2}"
      ;;
    both)
      "${ROOT}/run.sh" super "${@:2}"
      exec "${ROOT}/Snap/run.sh" "${@:2}"
      ;;
    all)
      "${ROOT}/run.sh" super "${@:2}"
      "${ROOT}/Snap/run.sh" "${@:2}"
      exec "${ROOT}/EcosystemMCP/run.sh" "${@:2}"
      ;;
    --reset)
      RESET_PERMISSIONS=1
      RESET_REASON="--reset"
      RESET_PRIVILEGED_HELPER=1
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
  -project "${ROOT}/Super.xcodeproj"
  -scheme "${SCHEME}"
  -configuration "${CONFIG}"
  -destination 'platform=macOS'
)
# Debug keeps its DEBUG-only conveniences but compiles optimized, packages
# included: Phonon's decoder runs as Swift on the CPU and is 6-8x slower at
# -Onone (7 s of speech: 98 ms vs 15 ms). OPTIMIZE=0 restores -Onone.
if [[ "${OPTIMIZE:-1}" == 1 ]]; then
  BUILD_ARGS+=(SWIFT_OPTIMIZATION_LEVEL=-O GCC_OPTIMIZATION_LEVEL=s)
fi

# Prefer a real Apple identity so TCC keys grants to Team ID + bundle ID.
# Ad-hoc (-) changes identity every binary rewrite and forces re-prompts.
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

# Snapshot of what TCC binds grants to (not the CDHash).
# CDHash changes every rebuild; Team + designated requirement should not.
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
    echo "==> Signing identity changed since last install — will reset TCC so"
    echo "    System Settings does not keep a grant for the old binary identity."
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

# Drop Launch Services references to every on-disk copy except the install path
# we launch from (stops Privacy UI listing DerivedData / old names).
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
    "${HOME}/Applications/Super.app"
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
  # Super uses Accessibility + Input Monitoring heavily; ScreenCapture less so,
  # but reset the same families the old script wiped so Settings is clean.
  tccutil reset ScreenCapture "${BUNDLE_ID}" 2>/dev/null || true
  tccutil reset Accessibility "${BUNDLE_ID}" 2>/dev/null || true
  tccutil reset ListenEvent "${BUNDLE_ID}" 2>/dev/null || true
  tccutil reset All "${BUNDLE_ID}" 2>/dev/null || true
  tccutil reset All "${FINDER_EXTENSION_ID}" 2>/dev/null || true
  if [[ -d "${INSTALLED_APP:-}" ]]; then
    "${LSREGISTER}" -u "${INSTALLED_APP}" >/dev/null 2>&1 || true
    "${LSREGISTER}" -f "${INSTALLED_APP}" >/dev/null 2>&1 || true
  fi
}

# Install by updating the existing bundle in place when possible. Delete+replace
# of the whole .app tends to leave System Settings bound to a dead code identity
# while still showing Super as enabled. Use rsync --delete so stale sealed
# resources from older builds cannot invalidate the new signature.
install_app() {
  local built="$1"
  local installed="$2"

  if [[ -d "${installed}" ]]; then
    local old_finder="${installed}/Contents/PlugIns/${FINDER_EXTENSION_NAME}"
    if [[ -d "${old_finder}" ]]; then
      /usr/bin/pluginkit -r "${old_finder}" >/dev/null 2>&1 || true
    fi
    echo "==> Updating in place: ${installed}"
    rsync -a --delete "${built}/" "${installed}/"
  else
    echo "==> Installing ${installed}"
    ditto "${built}" "${installed}"
  fi
  codesign --verify --deep --strict "${installed}"
}

wait_for_active_dictation() {
  [[ "${WAIT_FOR_DICTATION}" == "1" ]] || return 0
  local waited=0
  local last_phase=""
  local content pid phase comm

  while [[ -f "${ACTIVE_DICTATION_FILE}" ]]; do
    content="$(cat "${ACTIVE_DICTATION_FILE}" 2>/dev/null || true)"
    if [[ -z "${content}" ]]; then
      break
    fi
    pid="$(printf '%s' "${content}" | sed -nE 's/.*"pid"[[:space:]]*:[[:space:]]*([0-9]+).*/\1/p')"
    phase="$(printf '%s' "${content}" | sed -nE 's/.*"phase"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p')"

    # Ignore stale lock files from crashed or exited Super processes.
    if [[ -z "${pid}" ]] || ! kill -0 "${pid}" 2>/dev/null; then
      rm -f "${ACTIVE_DICTATION_FILE}" 2>/dev/null || true
      break
    fi
    comm="$(ps -p "${pid}" -o comm= 2>/dev/null || true)"
    if [[ "${comm}" != *Super* ]]; then
      rm -f "${ACTIVE_DICTATION_FILE}" 2>/dev/null || true
      break
    fi

    if [[ "${waited}" -eq 0 ]]; then
      echo "==> Super dictation in progress (${phase:-active}, pid ${pid}) — holding restart until pasted or copied to clipboard..."
      waited=1
      last_phase="${phase}"
    elif [[ -n "${phase}" && "${phase}" != "${last_phase}" ]]; then
      echo "    dictation phase: ${phase}..."
      last_phase="${phase}"
    fi
    sleep 0.2
  done

  if [[ "${waited}" -eq 1 ]]; then
    echo "==> Dictation finished — continuing restart."
  fi
}

stop_previous_super() {
  wait_for_active_dictation

  echo "==> Stopping previous Super instances..."
  # Leave SuperPrivilegedHelper running until Super exits so quit-time
  # XPC restore can still put fans / SleepDisabled back.
  if pgrep -x Super >/dev/null 2>&1; then
    # Ask Super to quit cleanly first so applicationShouldTerminate flushes
    # clipboard restoration and restores fan/sleep state.
    osascript -e "tell application id \"${BUNDLE_ID}\" to quit" >/dev/null 2>&1 || true
    for _ in {1..30}; do
      if ! pgrep -x Super >/dev/null 2>&1; then
        break
      fi
      sleep 0.1
    done
  fi

  if pgrep -x Super >/dev/null 2>&1; then
    pkill -x Super 2>/dev/null || true
    pkill -f "Super.app/Contents/MacOS/Super" 2>/dev/null || true
    for _ in {1..20}; do
      if ! pgrep -x Super >/dev/null 2>&1; then
        break
      fi
      sleep 0.1
    done
  fi

  pkill -x SuperFinderSync 2>/dev/null || true
  pkill -f "SuperFinderSync.appex" 2>/dev/null || true

  if pgrep -x Super >/dev/null 2>&1; then
    echo "error: an old Super process would not stop" >&2
    exit 1
  fi
}

choose_signing_args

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
verify_signing_team "${BUILT_APP}/Contents/MacOS/SuperPrivilegedHelper"
BUILT_FINDER_EXTENSION="${BUILT_APP}/Contents/PlugIns/${FINDER_EXTENSION_NAME}"
if [[ -d "${BUILT_FINDER_EXTENSION}" ]]; then
  verify_signing_team "${BUILT_FINDER_EXTENSION}"
fi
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

stop_previous_super

install_app "${BUILT_APP}" "${INSTALLED_APP}"

mkdir -p "${IDENTITY_STATE_DIR}"
maybe_flag_identity_change_reset "${INSTALLED_APP}"

# Keep TCC and the recorded app identity consistent even if privileged-helper
# maintenance fails later in this run.
if [[ "${RESET_PERMISSIONS}" -eq 1 ]]; then
  reset_tcc
else
  echo "==> Keeping existing TCC permissions (pass --reset if Settings shows Super enabled but features still fail)."
fi
commit_identity_state

EXECUTABLE_NAME="$(
  plutil -extract CFBundleExecutable raw -o - "${INSTALLED_APP}/Contents/Info.plist"
)"
EXECUTABLE_PATH="${INSTALLED_APP}/Contents/MacOS/${EXECUTABLE_NAME}"

# SMAppService owns the root daemon, so unprivileged launchctl/pkill cannot
# reliably reload it. Ask the installed app to update its own registration.
if [[ "${RESET_PRIVILEGED_HELPER}" -eq 1 ]]; then
  echo "==> Resetting privileged helper registration..."
  "${EXECUTABLE_PATH}" --reset-privileged-helper
else
  echo "==> Reloading the registered privileged helper if needed..."
  "${EXECUTABLE_PATH}" --reload-privileged-helper
fi

# Single source of truth for Launch Services / Privacy UI.
unregister_stale_app_copies "${INSTALLED_APP}"
"${LSREGISTER}" -f "${INSTALLED_APP}" >/dev/null

FINDER_EXTENSION="${INSTALLED_APP}/Contents/PlugIns/${FINDER_EXTENSION_NAME}"
echo "==> Registering and enabling Finder Sync extension ${FINDER_EXTENSION_ID}..."
if [[ -d "${FINDER_EXTENSION}" ]]; then
  /usr/bin/pluginkit -a "${FINDER_EXTENSION}" >/dev/null 2>&1 || true
else
  echo "    warning: Finder Sync appex not found at ${FINDER_EXTENSION}"
fi
/usr/bin/pluginkit -e use -i "${FINDER_EXTENSION_ID}" >/dev/null 2>&1 || true
# Nudge Finder so it reloads embedded extensions after install.
/usr/bin/killall Finder >/dev/null 2>&1 || true

echo "==> Launching ${INSTALLED_APP}"
# `open` hands this shell's environment to the app. T3 Code SIGKILLs anything
# carrying its agent session's marker, so launch with a clean one, like Finder.
env -i HOME="${HOME}" USER="$(id -un)" LOGNAME="$(id -un)" TMPDIR="${TMPDIR:-/tmp}" \
  PATH=/usr/bin:/bin:/usr/sbin:/sbin open -n "${INSTALLED_APP}"
for _ in {1..30}; do
  if pgrep -f -x "${EXECUTABLE_PATH}" >/dev/null 2>&1; then
    echo "==> Super is running from ${INSTALLED_APP}"
    if [[ "${RESET_PERMISSIONS}" -eq 1 ]]; then
      echo ""
      echo "==> Permissions were reset (${RESET_REASON})."
      echo "    1. Grant Accessibility / Input Monitoring when prompted."
      echo "    2. If Super is listed and ON but features still fail, turn the"
      echo "       toggle OFF then ON again (binds the grant to this binary)."
      echo "    3. Fully quit Super and reopen if needed — some TCC grants only"
      echo "       apply after relaunch."
    fi
    echo "==> If context-menu items are missing, enable Super Finder under System Settings → Login Items & Extensions → Finder Extensions."
    exit 0
  fi
  sleep 0.1
done

echo "error: Super did not stay running from ${INSTALLED_APP}" >&2
exit 1
