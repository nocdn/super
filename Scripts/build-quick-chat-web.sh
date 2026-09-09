#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WEB="${ROOT}/QuickChatWeb"
# Xcode launched from Finder does not inherit the shell's Homebrew PATH.
export PATH="${PATH}:/opt/homebrew/bin:/usr/local/bin"
if ! command -v node >/dev/null || ! command -v npm >/dev/null; then
  printf 'error: Quick Chat requires Node.js 22+ to build (brew install node).\n' >&2
  exit 1
fi
LOCK="$(shasum -a 256 "${WEB}/package-lock.json")"
if [[ ! -d "${WEB}/node_modules" || ! -f "${WEB}/.installed-lock" || "$(<"${WEB}/.installed-lock")" != "${LOCK}" ]]; then
  npm --prefix "${WEB}" ci --no-audit --no-fund
  printf '%s' "${LOCK}" > "${WEB}/.installed-lock"
fi
node "${WEB}/build.mjs" "${1:-${WEB}/dist}"
