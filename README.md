# Solitude

A focused writing app for long-form work. Swift UI over a Rust core, with content stored as Markdown in Loro CRDTs. See [PLAN.md](PLAN.md).

## Layout

- `core/`: the Rust core (`solitude-core`), exposed to Swift with UniFFI.
- `uniffi-bindgen/`: the bindings generator, pinned to the same UniFFI version as the core.
- `apple/SolitudeCore/`: Swift package that wraps the core (xcframework + generated bindings).
- `spike/editor/`: Milestone 0 editor spike. Its `EditorKit` moves into the app in Milestone 3.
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

The script writes `apple/SolitudeCore/SolitudeCoreFFI.xcframework` and `apple/SolitudeCore/Sources/SolitudeCore/SolitudeCore.swift`. Both are generated, so they're not checked in; run the script after cloning and whenever the core changes.

> **Unverified, and probably wrong for a package dependency.** Xcode builds package dependencies before the app target's own script phases, so this needs an Aggregate target or a scheme pre-action instead. It gets fixed when the app target is created in Milestone 3 (see PLAN.md).

In an Xcode app target, add a Run Script build phase before Compile Sources that runs `"$SRCROOT/<path to>/scripts/build-core.sh"` with no flags. It picks up `CONFIGURATION` and `ARCHS` from Xcode, so Debug builds the current architecture and Release builds what the target asks for. Turn off "Based on dependency analysis" so cargo decides what to rebuild.
