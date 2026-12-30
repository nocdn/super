#!/usr/bin/env bash
set -euo pipefail

SRC="${1:?Usage: build-nanbeige-metallib.sh SOURCE_METAL OUTPUT_METALLIB}"
DEST="${2:?Usage: build-nanbeige-metallib.sh SOURCE_METAL OUTPUT_METALLIB}"

mkdir -p "$(dirname "${DEST}")"

# Skip recompilation only when output is newer than both source and this script,
# AND verified to contain the air64_v29 Metal 4 ABI.
if [[ -f "${DEST}" && "${DEST}" -nt "${SRC}" && "${DEST}" -nt "$0" ]] && grep -a -q "air64_v29" "${DEST}"; then
  exit 0
fi

TMP_AIR="$(mktemp "${TMPDIR:-/tmp}/nanbeige-kernels.XXXXXX.air")"
trap 'rm -f "${TMP_AIR}"' EXIT

# Xcode exports MACOSX_DEPLOYMENT_TARGET (e.g. 15.0 / 26.0), which forces
# `xcrun metal` down to air64_v28 (v1 cooperative_tensor ABI) and corrupts our
# NAX matmul2d lane layout! Clear deployment target env vars and compile for
# the native Metal 4 (air64_v29) v2 matmul2d ABI.
unset MACOSX_DEPLOYMENT_TARGET IPHONEOS_DEPLOYMENT_TARGET TVOS_DEPLOYMENT_TARGET WATCHOS_DEPLOYMENT_TARGET XROS_DEPLOYMENT_TARGET

xcrun -sdk macosx metal -std=metal4.0 -O2 -c "${SRC}" -o "${TMP_AIR}"
xcrun -sdk macosx metallib "${TMP_AIR}" -o "${DEST}"

if ! grep -a -q "air64_v29" "${DEST}"; then
  echo "error: ${DEST} did not compile as air64_v29 (found: $(strings "${DEST}" | grep -o 'air64_v[0-9a-z.-]*' | sort -u | tr '\n' ' '))" >&2
  rm -f "${DEST}"
  exit 1
fi
