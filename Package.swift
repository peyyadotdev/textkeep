// swift-tools-version:5.9
import PackageDescription

// Test-only package: exposes the pure logic (Message model + ReadState) to
// `swift test` without touching the Xcode app target. The app itself is still
// built from TextKeep.xcodeproj.
let package = Package(
    name: "TextKeepCore",
    platforms: [.macOS(.v13)],
    targets: [
        .target(
            name: "TextKeepCore",
            path: "TextKeep",
            sources: ["Models.swift", "ReadState.swift"]
        ),
        .testTarget(
            name: "TextKeepCoreTests",
            dependencies: ["TextKeepCore"],
            path: "Tests/TextKeepCoreTests"
        ),
    ]
)
