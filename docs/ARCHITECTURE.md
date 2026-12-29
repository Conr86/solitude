# Architecture

Solitude is a macOS app: a Swift UI over a Rust core. It's local-first. The device is the source of truth, and nothing waits on a network.

```
┌──────────────────────────────────────────────┐
│ Swift app                                    │
│  - SwiftUI: window, settings                 │
│  - AppKit NSOutlineView: the sidebar tree    │
│  - AppKit NSTextView: the editor             │
│  - Scans Markdown, styles it, hides markers  │
└───────────────┬──────────────────────────────┘
                │ UniFFI (UTF-16 positions across the boundary)
┌───────────────▼──────────────────────────────┐
│ Rust core                                    │
│  - Loro docs (workspace + per-document)      │
│  - SQLite persistence                        │
│  - Import, export, word counts               │
└──────────────────────────────────────────────┘
```

## Choices

| Area | Choice | Why |
|---|---|---|
| Content | Markdown text in a [Loro](https://loro.dev) `LoroText` | Your words are never trapped, and history and syncing are possible later. The dialect is in [MARKDOWN.md](MARKDOWN.md). |
| Editor | `NSTextView` on TextKit 1 | Hiding markers through the layout manager's glyph properties works well. The cost: Apple's inline Writing Tools need TextKit 2. See [EditorKit](../apple/EditorKit/README.md). |
| Markdown scanner | Swift, in the editor | It runs on every restyle, so it doesn't cross the bridge. |
| Sidebar | `NSOutlineView` | SwiftUI's `List` can't drag between levels of a tree. |
| Storage | One SQLite file | Holds Loro snapshots and updates. |
| IDs | UUIDv7 | Anything can be created offline. |

## The bridge

- **Errors.** Every fallible export returns `Result<_, CoreError>`, which Swift sees as `throws`. A panic in an exported function crashes the app, so don't `unwrap` anything that touches I/O or user data.
- **Threads.** Loro operations are fast and run on the caller's thread. SQLite only runs on the store's own thread, through async exports.
- **No large strings on hot paths.** Swift sends edits (position and inserted text), never whole documents, and the core answers from state it already holds.
- **UTF-16.** Every position that crosses the bridge is in UTF-16 code units, like `NSRange`.
- **Outside changes.** Each `Document` handle hears about changes made through other handles, as UTF-16 edits. The editor applies them and moves the selection with its text.

The Xcode project's `SolitudeCore` framework target builds the Rust core and its bindings in its first build phase, and the app depends on it. A SwiftPM dependency can't do this, because Xcode builds packages before any script phase. The `SolitudeCore` package is only for `swift test` of the bridge.

## Domain model

A **workspace** holds one tree. The core enforces its rules.

| Kind | What it is | Fields | Rules |
|---|---|---|---|
| `folder` | Plain grouping | `in_manuscript` (inside a project) | Anywhere |
| `project` | A story, with a manuscript | `world` (optional tree ID of a world) | Not inside a project or a world |
| `world` | Reference material for a setting, shared by any projects set there | | Not inside a project or a world |
| `document` | Any piece of writing; the only kind with text | `doc_id`, `in_manuscript` (inside a project) | Anywhere, but never has children |

- A document is in its project's **manuscript** when it, and every folder between it and the project, has `in_manuscript` set. Tree order is manuscript order. The flag means nothing outside a project.
- **Deleting** a node moves it, and everything under it, to Loro's deleted set. The content docs stay in SQLite.

## Storage

- Each workspace has one **workspace doc**, holding a `LoroTree` named `nodes` with every node and its metadata. Each document node has its own **content doc**, holding a `LoroText` named `content`, so opening a scene doesn't load the novel.
- Loro gives tree nodes their own IDs (`counter@peer`), used inside the tree. A document's `doc_id` is used everywhere else.
- **Never reuse a Loro peer ID** on two devices: their edits would corrupt each other. A fresh one is made each time a doc is loaded.
- Unsaved edits are written at most a second after the first one, as one Loro update. After 100 updates they're folded into a new snapshot.
- Opening a document that's already open returns the same doc, so two copies never save competing edits.

### Changing the schema

Append to `MIGRATIONS` in `core/src/db.rs`, and never edit a released entry. Before upgrading a store, the core copies it to `solitude.db.v<old version>.bak` beside it. A version of the app too old for a store refuses to open it, and leaves it as it was.

### Restoring a backup

A store can only be replaced while it's closed. So a restore first backs up the writing as it is, writes a request beside the store (`solitude.db.restore`) and quits. At the next launch, `PendingRestore` copies the backup beside the store, removes the old `-wal` and `-shm` files (SQLite would replay them onto the backup), and renames the copy into place. A request is tried once.

## Importing from Obsidian

- A Longform project (an index file and its scenes) becomes a project. Scenes in the index are in the manuscript, in that order; other files are kept out of it. A `format: single` file becomes a project with one document.
- For every other top-level folder the app asks whether it's a folder, a world or outlines. Outlines go into the project they're matched with, or become projects of their own.
- Hidden files are skipped silently, and other files that aren't Markdown with a warning. If an import fails, nothing is left behind.
