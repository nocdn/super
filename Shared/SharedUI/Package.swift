// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "SharedUI",
    platforms: [
        .macOS(.v26),
    ],
    products: [
        .library(name: "SharedUI", targets: ["SharedUI", "ScreenText"]),
    ],
    // Sparkle updates published copies of both apps (Docs/releases.md);
    // pinned exactly, as the release signer re-signs its parts.
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1"),
    ],
    targets: [
        .target(name: "SharedUI", dependencies: [.product(name: "Sparkle", package: "Sparkle")]),
        // Reads text on the screen, for both apps (Docs/screen-text.md).
        .target(
            name: "ScreenText",
            resources: [
                .process("Kernels.metal"),
                .copy("Resources/ScreenText.model"),
                .copy("Resources/ScreenText-LICENSE.txt"),
            ]
        ),
    ]
)
