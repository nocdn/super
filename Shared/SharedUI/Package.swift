// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "SharedUI",
    platforms: [
        .macOS(.v26),
    ],
    products: [
        .library(name: "SharedUI", targets: ["SharedUI"]),
    ],
    // Sparkle updates published copies of both apps (Docs/releases.md);
    // pinned exactly, as the release signer re-signs its parts.
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1"),
    ],
    targets: [
        .target(name: "SharedUI", dependencies: [.product(name: "Sparkle", package: "Sparkle")]),
    ]
)
