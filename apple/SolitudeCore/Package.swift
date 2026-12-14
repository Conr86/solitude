// swift-tools-version: 6.0
import PackageDescription

// Swift bindings to the Rust core. Run scripts/build-core.sh first: it builds
// SolitudeCoreFFI.xcframework and generates Sources/SolitudeCore/SolitudeCore.swift.
let package = Package(
    name: "SolitudeCore",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "SolitudeCore", targets: ["SolitudeCore"]),
    ],
    targets: [
        .binaryTarget(name: "SolitudeCoreFFI", path: "SolitudeCoreFFI.xcframework"),
        .target(name: "SolitudeCore", dependencies: ["SolitudeCoreFFI"]),
        .testTarget(name: "SolitudeCoreTests", dependencies: ["SolitudeCore"]),
    ]
)
