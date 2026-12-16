#!/usr/bin/env bash
# Native Bark 3.0 Pro checks on a model folder (model.safetensors, mlx/config.json),
# with an optional JSONL manifest of WAVs to transcribe and time.
# usage: Scripts/test-dictate-bark.sh [MODEL_DIRECTORY [MANIFEST OUTPUT [PASSES]]]
#        Scripts/test-dictate-bark.sh --download NEW_DIRECTORY   (checks the pinned download, then the model)
#        Scripts/test-dictate-bark.sh --lifecycle                (checks model switching and GPU memory release)
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
if [[ "${1:-}" == "--download" ]]; then
    MODEL="--download"
    shift
else
    MODEL="${1:-$HOME/Library/Application Support/bartoszbak.org.Super/Bark-3.0-Pro}"
    shift || true
fi
WORK="$(mktemp -d "${TMPDIR:-/tmp}/super-bark-checks.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/Sources/Checks"
cp "$ROOT/Super/DictateBarkModel.swift" "$ROOT/Super/DictateBark.swift" "$ROOT/Super/DictateFileDownload.swift" \
    "$ROOT/Super/DictateLocalModelResidency.swift" "$ROOT/Super/DictateWorkerDeadline.swift" \
    "$ROOT/Tests/DictateBarkIntegrationTests.swift" "$WORK/Sources/Checks/"
cat > "$WORK/Package.swift" <<'SWIFT'
// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "SuperBarkChecks",
    platforms: [.macOS(.v15)],
    dependencies: [.package(url: "https://github.com/ml-explore/mlx-swift", exact: "0.32.3")],
    targets: [.executableTarget(name: "Checks", dependencies: [.product(name: "MLX", package: "mlx-swift")])],
    swiftLanguageModes: [.v5]
)
SWIFT
# xcodebuild, not `swift build`: only it compiles MLX's Metal shaders.
(cd "$WORK" && xcodebuild -quiet -scheme SuperBarkChecks -configuration Release -destination "platform=macOS" \
    -derivedDataPath "$WORK/build" build)
"$WORK/build/Build/Products/Release/Checks" "$MODEL" "$@"
