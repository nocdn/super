#!/usr/bin/env bash

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
FIXTURE="${1:-${ROOT}/Tests/Fixtures/system-settings-titlebar.png}"
CURSOR_X="${2:-181}"
CURSOR_Y="${3:-46}"
OUTPUT_DIR="${SNAP_TEST_OUTPUT_DIR:-/tmp/snap-edge-detector-test}"
SIGNING_ARGS=(
  CODE_SIGN_STYLE=Manual
  "CODE_SIGN_IDENTITY=-"
  "DEVELOPMENT_TEAM="
)
if [[ $# -eq 0 ]]; then
  TEST_SELECTION="28,28,110,64"
else
  TEST_SELECTION="${SNAP_TEST_SELECTION:-}"
fi

cd "${ROOT}"

xcodebuild \
  -scheme snap \
  -configuration Debug \
  -destination 'platform=macOS' \
  -quiet \
  build \
  "${SIGNING_ARGS[@]}"

APP="$(
  xcodebuild \
    -scheme snap \
    -configuration Debug \
    -destination 'platform=macOS' \
    "${SIGNING_ARGS[@]}" \
    -showBuildSettings 2>/dev/null \
  | awk -F' = ' \
      '/^ *BUILT_PRODUCTS_DIR =/ { dir=$2 }
       /^ *FULL_PRODUCT_NAME =/ { name=$2 }
       END { print dir "/" name }'
)"
EXECUTABLE_NAME="$(plutil -extract CFBundleExecutable raw -o - "${APP}/Contents/Info.plist")"
EXECUTABLE="${APP}/Contents/MacOS/${EXECUTABLE_NAME}"

SNAP_TEST_IMAGE="${FIXTURE}" \
SNAP_TEST_X="${CURSOR_X}" \
SNAP_TEST_Y="${CURSOR_Y}" \
SNAP_TEST_SELECTION="${TEST_SELECTION}" \
SNAP_TEST_OUTPUT_DIR="${OUTPUT_DIR}" \
  "${EXECUTABLE}"

python3 - "${OUTPUT_DIR}/result.json" "${FIXTURE}" <<'PY'
import json
import pathlib
import sys

result_path = pathlib.Path(sys.argv[1])
fixture_path = pathlib.Path(sys.argv[2])
result = json.loads(result_path.read_text())

# The built-in fixture is a real System Settings window capture with the
# cursor fixed in the title bar. Allow a couple pixels for rendering changes.
if fixture_path.name == "system-settings-titlebar.png":
    expected = {
        "left": (102, 106),
        "right": (233, 237),
        "top": (18, 22),
        "bottom": (78, 82),
    }
    failures = []
    for edge, (lower, upper) in expected.items():
        actual = result["edges"][edge]
        if not lower <= actual <= upper:
            failures.append(f"{edge}: expected {lower}...{upper}, got {actual}")
    if failures:
        raise SystemExit("edge regression failed\n  " + "\n  ".join(failures))

    shrink_expected = {
        "left": (34, 38),
        "right": (100, 104),
        "top": (34, 38),
        "bottom": (54, 58),
    }
    shrink = result.get("shrinkWrap", {})
    for edge, (lower, upper) in shrink_expected.items():
        actual = shrink.get(edge)
        if actual is None or not lower <= actual <= upper:
            failures.append(
                f"shrink {edge}: expected {lower}...{upper}, got {actual}"
            )
    if failures:
        raise SystemExit("shrink-wrap regression failed\n  " + "\n  ".join(failures))

edges = result["edges"]
print(
    "edge detector passed: "
    f"left={edges['left']} right={edges['right']} "
    f"top={edges['top']} bottom={edges['bottom']}"
)
if "shrinkWrap" in result:
    shrink = result["shrinkWrap"]
    print(
        "shrink wrap passed: "
        f"left={shrink['left']} right={shrink['right']} "
        f"top={shrink['top']} bottom={shrink['bottom']}"
    )
PY

if [[ $# -eq 0 ]]; then
  for level in lenient strict; do
    SNAP_TEST_IMAGE="${FIXTURE}" \
    SNAP_TEST_X="${CURSOR_X}" \
    SNAP_TEST_Y="${CURSOR_Y}" \
    SNAP_TEST_SELECTION="${TEST_SELECTION}" \
    SNAP_TEST_TOLERANCE="${level}" \
    SNAP_TEST_OUTPUT_DIR="${OUTPUT_DIR}-tolerance-${level}" \
      "${EXECUTABLE}"
  done

  python3 - \
    "${OUTPUT_DIR}-tolerance-lenient/result.json" \
    "${OUTPUT_DIR}/result.json" \
    "${OUTPUT_DIR}-tolerance-strict/result.json" <<'PY'
import json
import pathlib
import sys

lenient, medium, strict = [
    json.loads(pathlib.Path(path).read_text())
    for path in sys.argv[1:4]
]
for expected, result in zip(("lenient", "medium", "strict"), (lenient, medium, strict)):
    if result.get("tolerance") != expected:
        raise SystemExit(
            f"tolerance harness failed: expected {expected}, got {result.get('tolerance')}"
        )

edges = [result["edges"] for result in (lenient, medium, strict)]
if not edges[0]["left"] >= edges[1]["left"] >= edges[2]["left"]:
    raise SystemExit(f"left tolerance ordering failed: {edges}")
if not edges[0]["right"] <= edges[1]["right"] <= edges[2]["right"]:
    raise SystemExit(f"right tolerance ordering failed: {edges}")
if not edges[0]["top"] >= edges[1]["top"] >= edges[2]["top"]:
    raise SystemExit(f"top tolerance ordering failed: {edges}")
if not edges[0]["bottom"] <= edges[1]["bottom"] <= edges[2]["bottom"]:
    raise SystemExit(f"bottom tolerance ordering failed: {edges}")

wraps = [result.get("shrinkWrap") for result in (lenient, medium, strict)]
if not all(wraps):
    raise SystemExit(f"tolerance shrink-wrap missing: {wraps}")
if not wraps[0]["left"] <= wraps[1]["left"] <= wraps[2]["left"]:
    raise SystemExit(f"shrink left tolerance ordering failed: {wraps}")
if not wraps[0]["right"] >= wraps[1]["right"] >= wraps[2]["right"]:
    raise SystemExit(f"shrink right tolerance ordering failed: {wraps}")
if not wraps[0]["top"] <= wraps[1]["top"] <= wraps[2]["top"]:
    raise SystemExit(f"shrink top tolerance ordering failed: {wraps}")
if not wraps[0]["bottom"] >= wraps[1]["bottom"] >= wraps[2]["bottom"]:
    raise SystemExit(f"shrink bottom tolerance ordering failed: {wraps}")

print(f"tolerance levels passed: lenient={edges[0]} medium={edges[1]} strict={edges[2]}")
PY
fi

COMPONENT_FIXTURE="${ROOT}/Tests/Fixtures/shrink-wrap-components.png"

run_wrap_case() {
  local name="$1"
  local cursor_x="$2"
  local cursor_y="$3"
  local selection="$4"
  local output="${OUTPUT_DIR}-${name}"

  SNAP_TEST_IMAGE="${COMPONENT_FIXTURE}" \
  SNAP_TEST_X="${cursor_x}" \
  SNAP_TEST_Y="${cursor_y}" \
  SNAP_TEST_SELECTION="${selection}" \
  SNAP_TEST_OUTPUT_DIR="${output}" \
    "${EXECUTABLE}"
}

# Text and its separate arrow must produce the same union bounds regardless of
# whether the initial selection is close, asymmetric, or farther away.
run_wrap_case text-close 100 50 '35,22,165,68'
run_wrap_case text-asymmetric 100 50 '30,18,170,72'
run_wrap_case text-far 100 50 '20,10,180,74'

# Two separate larger controls must be wrapped as one outer union.
run_wrap_case multiple-controls 170 130 '30,92,310,176'

# A uniform empty region must produce no wrapped result so the UI can fade it.
run_wrap_case empty 320 30 '300,10,345,60'

python3 - \
  "${OUTPUT_DIR}-text-close/result.json" \
  "${OUTPUT_DIR}-text-asymmetric/result.json" \
  "${OUTPUT_DIR}-text-far/result.json" \
  "${OUTPUT_DIR}-multiple-controls/result.json" \
  "${OUTPUT_DIR}-empty/result.json" <<'PY'
import json
import pathlib
import sys

def read(path):
    return json.loads(pathlib.Path(path).read_text())["shrinkWrap"]

def assert_edges(name, actual, expected):
    failures = []
    for edge, (lower, upper) in expected.items():
        value = actual.get(edge)
        if value is None or not lower <= value <= upper:
            failures.append(f"{edge}: expected {lower}...{upper}, got {value}")
    if failures:
        raise SystemExit(name + " failed\n  " + "\n  ".join(failures))

text_expected = {
    "left": (49, 51),
    "right": (151, 153),
    "top": (34, 36),
    "bottom": (56, 58),
}
for name, path in zip(
    ("text-close", "text-asymmetric", "text-far"),
    sys.argv[1:4],
):
    actual = read(path)
    assert_edges(name, actual, text_expected)
    print(f"{name} passed: {actual}")

multiple = read(sys.argv[4])
assert_edges(
    "multiple-controls",
    multiple,
    {
        "left": (46, 49),
        "right": (293, 295),
        "top": (101, 104),
        "bottom": (166, 168),
    },
)
print(f"multiple-controls passed: {multiple}")

empty = json.loads(pathlib.Path(sys.argv[5]).read_text())
if "shrinkWrap" in empty:
    raise SystemExit(f"empty-selection failed: unexpectedly wrapped {empty['shrinkWrap']}")
print("empty-selection passed: no wrapped bounds")
PY

CAP_OUTPUT="${OUTPUT_DIR}-ray-cap"
THIN_OUTPUT="${OUTPUT_DIR}-thin-ray"

SNAP_TEST_SYNTHETIC_RAY_CAPS=1 \
SNAP_TEST_X=50 \
SNAP_TEST_Y=40 \
SNAP_TEST_OUTPUT_DIR="${CAP_OUTPUT}" \
  "${EXECUTABLE}"

SNAP_TEST_SYNTHETIC_RAY_CAPS=1 \
SNAP_TEST_THIN_RAYS=1 \
SNAP_TEST_X=50 \
SNAP_TEST_Y=40 \
SNAP_TEST_OUTPUT_DIR="${THIN_OUTPUT}" \
  "${EXECUTABLE}"

python3 - "${CAP_OUTPUT}/result.json" "${THIN_OUTPUT}/result.json" <<'PY'
import json
import pathlib
import sys

cap, thin = [json.loads(pathlib.Path(path).read_text()) for path in sys.argv[1:]]
if cap.get("rayCaps") is not True or thin.get("rayCaps") is not False:
    raise SystemExit(f"ray-cap mode reporting failed: cap={cap} thin={thin}")
cap_expected = {
    "left": (30, 33),
    "right": (69, 71),
    "top": (30, 33),
    "bottom": (48, 51),
}
for edge, (lower, upper) in cap_expected.items():
    actual = cap["edges"][edge]
    if not lower <= actual <= upper:
        raise SystemExit(
            f"ray-cap {edge} collision failed: expected {lower}...{upper}, got {actual}"
        )
thin_expected = {
    "left": (0, 1),
    "right": (98, 99),
    "top": (0, 1),
    "bottom": (78, 79),
}
for edge, (lower, upper) in thin_expected.items():
    actual = thin["edges"][edge]
    if not lower <= actual <= upper:
        raise SystemExit(
            f"thin-ray {edge} failed: expected {lower}...{upper}, got {actual}"
        )
print(f"ray-cap collisions passed: cap-aware={cap['edges']} thin={thin['edges']}")
PY

echo "Annotated result: ${OUTPUT_DIR}/annotated.png"
echo "Text union result: ${OUTPUT_DIR}-text-asymmetric/annotated.png"
echo "Multi-item result: ${OUTPUT_DIR}-multiple-controls/annotated.png"
echo "Normalized input: ${OUTPUT_DIR}/normalized.png"
echo "Raw result:       ${OUTPUT_DIR}/result.json"
