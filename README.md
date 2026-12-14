# Solitude

A focused writing app for long-form work. Swift UI over a Rust core, with content stored as Markdown in Loro CRDTs. See [PLAN.md](PLAN.md).

## Layout

- `core/`: the Rust core (`solitude-core`), exposed to Swift with UniFFI.
- `uniffi-bindgen/`: the bindings generator, pinned to the same UniFFI version as the core.
- `apple/SolitudeCore/`: Swift package that wraps the core (xcframework + generated bindings), for `swift test` of the bridge.
- `apple/EditorKit/`: the editor (hidden-Markdown `NSTextView`). Doesn't know about the core.
- `apple/Solitude/`: the macOS app. `apple/project.yml` generates its Xcode project.
- `docs/MARKDOWN.md`: the Markdown dialect Solitude stores, displays, imports and exports.

## Building

Needs Xcode and rustup (`brew install rustup`). `rust-toolchain.toml` pins the Rust version, and rustup installs it on first use.

```sh
scripts/build-core.sh                       # debug, this Mac's architecture
scripts/build-core.sh --release --universal # optimised, arm64 + x86_64
cargo test                                  # Rust tests
(cd apple/SolitudeCore && swift test)       # Swift → Rust bridge tests
scripts/check.sh                            # everything CI runs: fmt, clippy, all tests
```

The script writes `apple/SolitudeCore/SolitudeCoreFFI.xcframework`, `apple/SolitudeCore/Sources/SolitudeCore/SolitudeCore.swift` and `target/swift-out/`. All are generated, so they're not checked in.

### The app

Needs XcodeGen (`brew install xcodegen`). The `.xcodeproj` is generated, not checked in:

```sh
cd apple && xcodegen && open Solitude.xcodeproj   # then ⌘R
```

Run `xcodegen` again after adding or removing files. You don't need to run `build-core.sh` first: the project's `SolitudeCore` framework target runs it as its first build phase, so the Rust core and bindings are always rebuilt before anything compiles against them. (A SwiftPM dependency can't do this, because Xcode builds packages before any script phase. So the app compiles the generated bindings itself and doesn't use the `SolitudeCore` package.)

The app keeps everything in `~/Library/Application Support/Solitude/solitude.db`. Set `SOLITUDE_STORE=/some/other.db` in the scheme's environment to try things without touching your writing.
