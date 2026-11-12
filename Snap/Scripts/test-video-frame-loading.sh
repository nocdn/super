#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/snap-video-frames.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# A synthetic recording with duplicate leading presentation timestamps
# reproduces AVAssetImageGenerator's -11832 / -12431 failure. No private
# recordings are copied into the repository. FFmpeg may warn about timestamps.
ffmpeg -v error -f lavfi -i 'testsrc2=s=160x90:r=60:d=0.5' \
  -vf 'setpts=if(eq(N\,1)\,0\,PTS)' -fps_mode passthrough \
  -c:v libx264 -pix_fmt yuv420p "$WORK/duplicate.mp4"
ffmpeg -v error -f lavfi -i 'testsrc2=s=160x90:r=30:d=0.5' \
  -c:v libx264 -pix_fmt yuv420p "$WORK/normal.mp4"
ffmpeg -v error -i "$WORK/normal.mp4" -c copy \
  -metadata:s:v:0 rotate=90 "$WORK/rotated.mp4"
ffmpeg -v error -f lavfi -i 'sine=duration=0.5' -c:a aac "$WORK/audio.m4a"
printf 'invalid movie' > "$WORK/broken.mp4"

xcrun swiftc -parse-as-library -swift-version 6 \
  "$ROOT/snap/Services/VideoFrameService.swift" \
  "$ROOT/snap/Services/RecordedVideoPreviewService.swift" \
  "$ROOT/Tests/VideoFrameLoadingTests.swift" -o "$WORK/tests"
"$WORK/tests" "$WORK" "$@"
