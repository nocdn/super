#!/usr/bin/env bash
set -euo pipefail

# Run against the Debug app installed by ./run.sh snap. The harness uses
# synthetic pixels and skips overlays, input monitors, and permission prompts.
APP="${1:-/Applications/Snap Snap.app}"
SNAP_TEST_HELD_MEASUREMENT_EDITS=1 \
  "${APP}/Contents/MacOS/Snap Snap" \
  -snap.measuring.tolerance.scroll-to-scrub YES
