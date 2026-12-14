// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "EditorSpike",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "EditorKit"),
        .executableTarget(name: "EditorSpike", dependencies: ["EditorKit"]),
        .testTarget(name: "EditorKitTests", dependencies: ["EditorKit"]),
    ],
    swiftLanguageModes: [.v5]
)
