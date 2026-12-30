# Solitude

A quiet Mac app for writing long-form fiction.

It's markdown behind the scenes. Asterisks, hashes and other markers stay hidden until the cursor enters their paragraph. Everything lives on your Mac, saves as you type, and exports to plain Markdown whenever you want to share it, or if ever you want to move to something else.

![Solitude, with a project's manuscript open](.github/images/screenshot.png)

## What it does

- **An editor that stays out of the way.** Libre Baskerville on a calm page. The paragraph you're writing is at full strength, and the rest is softened. Dialogue highlighting, typewriter scrolling and full screen are all optional.
- **Projects, manuscripts and worlds.** Organise writing in a tree of projects, folders and documents. Open a project to see just its **Manuscript**, its **Outlines & Notes**, and the **world** it's linked to. Dragging a document between sections puts it in the manuscript or takes it out.
- **Word counts and session goals.** See a count for the open document and for the whole manuscript, and set a goal for each writing session.
- **Your words are never trapped.** Export a manuscript as one compiled `.md` file, or a project, world or folder as a folder of `.md` files. Import an Obsidian vault, including [Longform](https://github.com/kevboh/longform) projects.
- **Backups you can restore from inside the app.** Solitude copies everything into a backup folder of your choice, which can be in iCloud Drive or Dropbox. File → Restore Backup… brings one back, and the restore can be undone too.

Solitude runs on macOS 14 or later. It's a personal project, used every day for real writing.

## How it's built

A SwiftUI app with an AppKit editor (`NSTextView`, TextKit 1), over a Rust core that it calls through [UniFFI](https://mozilla.github.io/uniffi-rs/). The core keeps each document as Markdown in a [Loro](https://loro.dev) CRDT, and stores everything in one SQLite file. Every ID is a UUIDv7, so nothing depends on a server. Sync between devices is planned, and the data model is ready for it.

### Layout

- `core/`: the Rust core (`solitude-core`), exposed to Swift with UniFFI.
- `uniffi-bindgen/`: the bindings generator, pinned to the same UniFFI version as the core.
- `apple/SolitudeCore/`: Swift package that wraps the core (xcframework + generated bindings), for `swift test` of the bridge.
- `apple/EditorKit/`: the editor. It doesn't know about the core.
- `apple/Solitude/`: the macOS app. `apple/project.yml` generates its Xcode project.
- `scripts/`: building the core, running every check, installing the app, and taking the README screenshot.

## Building

Needs Xcode, rustup (`brew install rustup`) and XcodeGen (`brew install xcodegen`). `rust-toolchain.toml` pins the Rust version, and rustup installs it on first use.

```sh
cd apple && xcodegen && open Solitude.xcodeproj   # then ⌘R
```

The `.xcodeproj` is generated, not checked in. Run `xcodegen` again after adding or removing files. The project's `SolitudeCore` framework target rebuilds the Rust core and its Swift bindings as its first build phase, so the app shouldn't compile against stale bindings. (A SwiftPM dependency can't do this, because Xcode builds packages before any script phase. So the app compiles the generated bindings itself and doesn't use the `SolitudeCore` package.)

### Tests

```sh
scripts/check.sh                            # everything CI runs: fmt, clippy, all tests
cargo test                                  # Rust tests
(cd apple/SolitudeCore && swift test)       # Swift → Rust bridge tests
(cd apple/EditorKit && swift test)          # editor tests
```

To build the core alone:

```sh
scripts/build-core.sh                       # debug, this Mac's architecture
scripts/build-core.sh --release --universal # optimised, arm64 + x86_64
```

### Sample data

`core/examples/sample_store.rs` writes a store of sample writing: *The Drowned Bell*, a short novel in progress with an outline, notes and a linked world.

```sh
scripts/screenshot.sh            # retakes .github/images/screenshot.png (--dark for the dark theme)
scripts/screenshot.sh --open     # leaves the sample app running, to try things on
cargo run -p solitude-core --example sample_store -- /tmp/sample.db   # just the store
```

The script builds a separate copy of the app with its own bundle ID and its own store in `target/sample/`, so it never touches your writing or your preferences. The first run asks for Accessibility and Screen Recording permission for your terminal.

### Installing

```sh
scripts/install-app.sh        # Release build, ad-hoc signed, into /Applications (quit Solitude first)
```

The installed app keeps everything in `~/Library/Application Support/Solitude/solitude.db`. Debug builds (from Xcode) use `~/Library/Application Support/Solitude Debug/` instead, so working on the app never touches your writing. Set `SOLITUDE_STORE=/some/other.db` in the scheme's environment to use another store.

## Backups

The app copies the whole store into a backup folder when it opens, every hour, and when it quits (`Store.back_up`, SQLite's `VACUUM INTO`). It keeps the 10 newest copies and one a day for 30 days. The folder defaults to `Backups` next to the store; choose another in Settings (⌘,). Each copy is one complete file, so the backup folder can be in iCloud Drive or Dropbox. The live store can't: sync services copy its `-wal` and `-shm` files separately and can corrupt it.

To restore one, choose File → Restore Backup… (or Settings → Backups). Solitude first saves and backs up your writing as it is now, marked "before restore" and kept for 30 days, so a restore can be undone the same way. It then quits, swaps the backup in for the store at the next launch (before opening it), and reopens itself.

To restore by hand instead, or a backup from somewhere else: quit Solitude, delete `solitude.db`, `solitude.db-wal` and `solitude.db-shm` from the store folder, and copy the backup there as `solitude.db`.

## History

Solitude started in 2023 as a web app: React and Tiptap over a Fastify + Prisma server, wrapped in Tauri. Its server-assigned IDs and one-HTML-blob-per-page storage couldn't support offline work or safe sync, so it was rebuilt from scratch in 2026. The old app is preserved at the [`legacy-v1`](https://github.com/Conr86/solitude/tree/legacy-v1) tag.

## Licence

[MIT](LICENSE). The app also contains [third-party software](apple/Solitude/THIRD-PARTY-NOTICES.txt) under its own licences.
