# Solitude

A focused macOS app for writing novels and other long-form work. Your writing stays on your Mac, stored as Markdown, and exports to plain Markdown files at any time.

It needs macOS 14 or later. There's no release yet; to try it, [build it](#building).

## Layout

- `core/`: the Rust core (`solitude-core`), exposed to Swift with UniFFI.
- `uniffi-bindgen/`: the bindings generator, pinned to the same UniFFI version as the core.
- `apple/SolitudeCore/`: Swift package that wraps the core (xcframework + generated bindings), for `swift test` of the bridge.
- `apple/EditorKit/`: the editor (hidden-Markdown `NSTextView`). Doesn't know about the core.
- `apple/Solitude/`: the macOS app. `apple/project.yml` generates its Xcode project.
- `docs/ARCHITECTURE.md`: how it fits together, and the rules the core keeps.
- `docs/MARKDOWN.md`: the Markdown dialect Solitude stores, displays, imports and exports.
- `docs/RELEASING.md`: how to make a release.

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

Run `xcodegen` again after adding or removing files. You don't need to run `build-core.sh` first: the project's `SolitudeCore` framework target runs it as its first build phase, so the Rust core and bindings are always rebuilt before anything compiles against them.

### Installing

```sh
scripts/install-app.sh        # Release build, ad-hoc signed, into /Applications (quit Solitude first)
```

The installed app keeps everything in `~/Library/Application Support/Solitude/solitude.db`. Debug builds (from Xcode) use `~/Library/Application Support/Solitude Debug/` instead, so working on the app never touches your writing. Set `SOLITUDE_STORE=/some/other.db` in the scheme's environment to use another store.

### Backups

The app copies the whole store into a backup folder when it opens, every hour, and when it quits (`Store.back_up`, SQLite's `VACUUM INTO`). It keeps the 10 newest copies and one a day for 30 days. The folder defaults to `Backups` next to the store; choose another in Settings (⌘,). Each copy is one complete file, so the backup folder can be in iCloud Drive or Dropbox. The live store can't: sync services copy its `-wal` and `-shm` files separately and can corrupt it.

To restore one, choose File → Restore Backup… (or Settings → Backups). Solitude saves and backs up your writing as it is first, marked "before restore" and kept for 30 days, so a restore can be undone the same way. It then quits, puts the backup in place of the store at the next launch (before opening it), and reopens itself.

To restore by hand instead, or a backup from somewhere else: quit Solitude, delete `solitude.db`, `solitude.db-wal` and `solitude.db-shm` from the store folder, and copy the backup there as `solitude.db`.

## Licence

[MIT](LICENSE). The app also contains [third-party software](apple/Solitude/THIRD-PARTY-NOTICES.txt) under its own licences.
