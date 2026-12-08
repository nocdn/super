#!/usr/bin/env bash
set -euo pipefail

SRC="${1:?Usage: build-cohere-metallib.sh SOURCE_METAL OUTPUT_METALLIB}"
DEST="${2:?Usage: build-cohere-metallib.sh SOURCE_METAL OUTPUT_METALLIB}"

mkdir -p "$(dirname "${DEST}")"

# Skip recompilation when the output is already newer than the source.
if [[ -f "${DEST}" && "${DEST}" -nt "${SRC}" ]]; then
  exit 0
fi

TMP_AIR="$(mktemp "${TMPDIR:-/tmp}/cohere-kernels.XXXXXX.air")"
trap 'rm -f "${TMP_AIR}"' EXIT

xcrun -sdk macosx metal -std=metal4.0 -mmacos-version-min=26.0 -ffast-math -O2 -c "${SRC}" -o "${TMP_AIR}"
xcrun -sdk macosx metallib "${TMP_AIR}" -o "${DEST}"
