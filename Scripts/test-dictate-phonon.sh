#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/super-phonon-native.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/Sources/Checks"
cp "$ROOT/Super/DictatePhonon.swift" "$ROOT/Super/DictateLocalModelResidency.swift" "$ROOT/Super/DictateWorkerDeadline.swift" \
    "$ROOT/Tests/DictatePhononIntegrationTests.swift" "$WORK/Sources/Checks/"
cat > "$WORK/Package.swift" <<'SWIFT'
// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "SuperPhononChecks",
    platforms: [.macOS(.v15)],
    dependencies: [.package(url: "https://github.com/fermionresearch/phonon-coreml", revision: "bf59e574639b060e30ee1a3f9c0e003fed5744c8")],
    targets: [.executableTarget(name: "Checks", dependencies: [.product(name: "PhononCoreML", package: "phonon-coreml")])],
    swiftLanguageModes: [.v5]
)
SWIFT
swift run --package-path "$WORK" -c release Checks "$@"
