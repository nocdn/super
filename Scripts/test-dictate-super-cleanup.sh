#!/usr/bin/env bash
# Super Cleanup decoding checks: greedy vs prompt-lookup speculation on the
# installed model (or MODEL_DIRECTORY), with optional transcripts to time.
# usage: Scripts/test-dictate-super-cleanup.sh [MODEL_DIRECTORY] [TRANSCRIPTS_JSON]
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/super-cleanup-checks.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/Sources/Checks"
cp "$ROOT/Super/DictateSuperCleanupModel.swift" "$ROOT/Super/DictateSuperCleanupKernels.swift" "$ROOT/Super/DictateSuperCleanupNumbers.swift" "$ROOT/Tests/DictateSuperCleanupDecoderTests.swift" "$WORK/Sources/Checks/"
cat > "$WORK/Package.swift" <<'SWIFT'
// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "SuperCleanupChecks",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(url: "https://github.com/ml-explore/mlx-swift", exact: "0.32.3"),
        .package(url: "https://github.com/ml-explore/mlx-swift-lm", exact: "3.32.3"),
        .package(url: "https://github.com/huggingface/swift-transformers", exact: "1.3.5"),
    ],
    targets: [.executableTarget(name: "Checks", dependencies: [
        .product(name: "MLX", package: "mlx-swift"),
        .product(name: "MLXNN", package: "mlx-swift"),
        .product(name: "MLXLLM", package: "mlx-swift-lm"),
        .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
        .product(name: "Tokenizers", package: "swift-transformers"),
    ])],
    swiftLanguageModes: [.v5]
)
SWIFT
# xcodebuild, not `swift build`: only it compiles MLX's Metal shaders.
(cd "$WORK" && xcodebuild -quiet -scheme SuperCleanupChecks -configuration Release -destination "platform=macOS" \
    -derivedDataPath "$WORK/build" build)
"$WORK/build/Build/Products/Release/Checks" "$@"
