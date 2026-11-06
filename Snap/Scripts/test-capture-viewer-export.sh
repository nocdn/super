#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/snap-viewer-export.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
# Optional source argument exercises a real affected recording without
# replacing it. Otherwise generate a video whose audio ends much earlier.
SOURCE="${1:-$WORK/short-audio.mp4}"
if [[ $# -eq 0 ]]; then
  ffmpeg -v error -f lavfi -i 'color=c=blue:s=160x320:r=30:d=28.2' \
    -f lavfi -i 'anullsrc=r=44100:cl=stereo' -filter:a 'atrim=duration=0.46' \
    -t 28.2 -c:v libx264 -preset ultrafast -pix_fmt yuv420p -c:a aac "$SOURCE"
fi
xcrun swiftc -parse-as-library \
  "$ROOT/snap/Overlay/CaptureViewerExportTracks.swift" \
  "$ROOT/Tests/CaptureViewerExportTests.swift" -o "$WORK/tests"
"$WORK/tests" "$SOURCE" "$WORK"
