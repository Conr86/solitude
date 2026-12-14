// swift-tools-version: 6.0
import PackageDescription

// The editor: hidden-Markdown NSTextView on TextKit 1. It doesn't know about
// the core; the app connects it to a document through `EditorBacking`.
let package = Package(
    name: "EditorKit",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "EditorKit", targets: ["EditorKit"]),
    ],
    targets: [
        // Libre Baskerville, under the SIL Open Font License (Fonts/OFL.txt).
        .target(name: "EditorKit", resources: [.copy("Fonts")]),
        .testTarget(name: "EditorKitTests", dependencies: ["EditorKit"]),
    ]
)
