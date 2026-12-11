#!/usr/bin/env bash

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP_DIRECTORY="$(mktemp -d "${TMPDIR:-/tmp}/super-transcribe-file-sound-tests.XXXXXX")"

trap 'rm -rf "${TEMP_DIRECTORY}"' EXIT

if ! command -v ffmpeg >/dev/null; then
  echo "error: this test makes its files with FFmpeg (brew install ffmpeg)" >&2
  exit 1
fi

PICTURE=(-f lavfi -i "testsrc2=s=320x240:r=10:d=2")
TONE=(-f lavfi -i "sine=frequency=1000:duration=2:sample_rate=44100")
SECOND_TONE=(-f lavfi -i "sine=frequency=3000:duration=2:sample_rate=44100")

make_file() {
  ffmpeg -nostdin -y -loglevel error "$@"
}
tone() {
  local name="$1"
  shift
  make_file "${PICTURE[@]}" "${TONE[@]}" "$@" "${TEMP_DIRECTORY}/tone.${name}"
}

for name in mp4 mov m4v mkv 3gp; do tone "${name}" -c:v mpeg4 -c:a aac; done
tone mpg -c:v mpeg2video -r 25 -c:a mp2
tone m2ts -c:v mpeg2video -r 25 -c:a ac3
tone webm -c:v libvpx -c:a libopus
tone avi -c:v mpeg4 -c:a mp3
tone wmv -c:v wmv2 -c:a wmav2
tone flv -c:v flv1 -c:a mp3
for name in wav mp3; do make_file "${TONE[@]}" "${TEMP_DIRECTORY}/tone.${name}"; done
make_file "${PICTURE[@]}" "${TONE[@]}" "${SECOND_TONE[@]}" -map 0:v -map 1:a -map 2:a \
  -c:v mpeg4 -c:a aac -disposition:a default "${TEMP_DIRECTORY}/two-tracks.mov"
for name in mp4 mkv; do make_file "${PICTURE[@]}" -c:v mpeg4 "${TEMP_DIRECTORY}/silent.${name}"; done

xcrun swiftc \
  -parse-as-library \
  -swift-version 5 \
  -framework AVFoundation \
  -framework AudioToolbox \
  "${ROOT}/Super/DictateAudioProcessor.swift" \
  "${ROOT}/Super/DictateAudioRecovery.swift" \
  "${ROOT}/Super/TranscribeFileSound.swift" \
  "${ROOT}/Tests/TranscribeFileSoundTests.swift" \
  -o "${TEMP_DIRECTORY}/tests"

"${TEMP_DIRECTORY}/tests" "${TEMP_DIRECTORY}"
