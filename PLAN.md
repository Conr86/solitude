# Solitude — Rebuild Plan

A focused, beautiful writing app for long-form work (novels, chapters, scenes), with robust local storage now and sync later.

This is a ground-up rebuild. The previous version (React + Tiptap + Fastify + Prisma, wrapped in Tauri) was a server-backed CRUD app. Its primitives prevented offline work and safe syncing:

- Autoincrement integer IDs meant clients couldn't create anything without the server.
- Content was stored as a single HTML string per page, so concurrent edits meant last-write-wins.
- The desktop app was a thin webview over a server-dependent frontend.

The original intent was to write the rebuild by hand; the priority is now getting to daily use, so it's built with Claude. The legacy app is preserved at the `legacy-v1` tag.

---

## Guiding principles

1. **Local-first.** The device is the source of truth. The app never waits on a network. A server, when it exists, is a peer that stores and relays changes.
2. **Your words are never trapped.** Content is Markdown inside a CRDT, and export is a first-class feature. No NovelWriter-style lock-in.
3. **History is built in.** Revisions come from the data model (Loro history), not from a backup job bolted on later.
4. **The editor is the product.** Everything else stays small and quiet.
5. **Simple, but no simpler.** Get to daily use quickly, and don't add complexity until real use asks for it.

---

## Key decisions

| Area | Decision | Notes |
|---|---|---|
| Platform | macOS only (for now) | Web may come later by reusing the Rust core via WASM. |
| UI | Swift: SwiftUI for app chrome, AppKit `NSTextView` for the editor and `NSOutlineView` for the sidebar tree | SwiftUI `TextEditor` is too limited for the styling and CRDT binding we need, and SwiftUI's `List` can't drag between levels of a tree. |
| Text system | **TextKit 1** | Decided in Milestone 0. Hiding markers with glyph properties in the `NSLayoutManager` delegate is well-trodden and works. Trade-off: Apple's inline Writing Tools need TextKit 2, so we only get the panel version. |
| Business logic | Rust core library | Owns storage, CRDT, export, word counts. Later: sync client. |
| Swift/Rust bridge | UniFFI | Built into an xcframework. Swift never talks to Loro directly. See [Core API conventions](#core-api-conventions). |
| CRDT | [Loro](https://loro.dev) | Text CRDT for content, movable tree for structure, history for revisions. |
| Content model | Markdown text in a `LoroText` | Not rich-text marks, not a block tree. |
| Markdown dialect | Line-oriented subset of CommonMark | One line is one block; inline styles never cross a line. Spec: [docs/MARKDOWN.md](docs/MARKDOWN.md). |
| Markdown display | Hidden syntax, revealed for the paragraph containing the cursor | Bear / Obsidian Live Preview feel, but reveal is paragraph-level. |
| Parser | Swift `MarkdownScanner`, in the editor | Implements the dialect spec on UTF-16 directly, on the hot path, with no FFI call per restyle. Move it to Rust only when a second consumer needs the same spans. A web client wouldn't: CodeMirror has its own parser. |
| Local storage | SQLite via `rusqlite` | Stores Loro snapshots and update blobs. |
| IDs | UUIDv7 everywhere | Clients can create anything offline. |
| Markdown mirror | **No** continuous mirror | Replaced by export plus optional scheduled backup export. |
| Server / sync | **Deferred** | Design for it (IDs, workspace scoping); build after daily use. |

---

## Architecture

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
│  - Export / compile, word counts             │
│  - (later) sync client                       │
└──────────────────────────────────────────────┘
```

### Core API conventions

Settle these in Milestone 2, before the API surface grows.

- **Errors.** One `CoreError` enum (`#[derive(uniffi::Error)]`). Every fallible export returns `Result<_, CoreError>`, which Swift sees as `throws`. A panic in an exported function crashes the app, so no `unwrap` on anything that touches I/O or user data.
- **Objects.** Stateful handles (a workspace, an open document) are `#[derive(uniffi::Object)]` types with interior locking, shared with Swift as `Arc`s.
- **Threading.** Loro operations are fast and synchronous, so they're fine on the main thread. SQLite I/O never runs on the main thread: it runs on a core-owned background thread, or through async exports.
- **No large strings on hot paths.** Don't send whole documents across the bridge per keystroke. Swift sends edits (position + inserted text) and the core answers from state it already holds. For example, word counts are computed from the `LoroText`, not from text passed in.
- **UTF-16 at the boundary.** Every position Swift sends or receives is in UTF-16 code units (`NSRange`). Any conversion to Loro's or Rust's units happens inside the core.

### Loro document layout

- **One workspace doc per workspace.** It holds the structure and metadata:
  - one `LoroTree` named `nodes`, holding every node in the workspace (see [Domain model](#domain-model))
  - per-node metadata in the node's meta map: `kind`, `title`, and the kind's own fields below
  - Loro assigns tree nodes their own IDs (`counter@peer`). They are not UUIDv7. Each document node's metadata stores its content doc's UUIDv7 `doc_id`, and that is the ID used everywhere outside the tree. Inside the tree (a project's `world`, the sidebar), nodes are named by their tree ID.
  - Sibling order uses Loro's fractional index. It is a per-load setting, not stored, so it is switched on every time the doc is opened.
- **One content doc per document node.** It holds a single `LoroText` of Markdown.
  - This keeps sync and load granular, so you don't load a whole novel to open one scene.
- **Peer IDs.** Never reuse a Loro peer ID on two devices. If two peers share an ID, their edits corrupt each other. Default: a fresh random peer ID each time a doc is loaded. Only persist one per device if version vectors grow enough to matter.

### Domain model

A **workspace** holds one tree. Most of it is ordinary folders and documents; two kinds of node are special containers.

| Kind | What it is | Fields | Rules |
|---|---|---|---|
| `folder` | Plain grouping | `in_manuscript` (inside a project) | Anywhere |
| `project` | A story, with a manuscript | `world` (optional tree ID of a world) | Not inside a project or a world |
| `world` | Reference material for a setting (characters, places…) shared by any projects set there | — | Not inside a project or a world |
| `document` | Any piece of writing; the only kind with text | `doc_id`, `in_manuscript` (inside a project) | Anywhere, but never has children |

- **Manuscript.** A document is in its project's manuscript when it and every folder between it and the project have `in_manuscript` set. Tree order defines manuscript order (Longform-style). A folder inside a project groups documents into a part, or a chapter made of scenes. New documents and folders inside a project start in the manuscript; anywhere else the flag is stored but means nothing until the node is moved into a project.
- **Outlines and planning** are documents inside their project, out of the manuscript. By convention an outline sits first. A story that has only been planned is a project holding only an outline.
- **Worlds.** A project can link to one world, so its world's material is close at hand while writing. Entry types (character, location…) are deliberately left out: a world's folders already sort it. If they're ever wanted, they're one optional metadata key, filled in from folder names. Per-type fields and links between entries come after that, if ever.
- **Loose notes** are documents in an ordinary folder (an inbox), or at the top level.
- **Deleting** a node moves it, and everything under it, to Loro's deleted set. The content docs stay in SQLite, so a deletion can be undone from history later. There's no trash UI yet.
- **Compile** joins a project's manuscript documents, in order, into one document. Export it to Markdown, and later docx/ePub via pandoc.

#### Example: an Obsidian writing vault, mapped

```
Workspace: Writing
├─ 📘 The Lighthouse          project · world → The Drowned Coast
│   ├─ Outline                ← from an Outlines folder (not in manuscript)
│   ├─ Notes                  a project note (not in manuscript)
│   ├─ Landfall               in manuscript, in Longform's order
│   └─ …
├─ 📘 The Ferryman            a single-file Longform story: a project with one document
│   ├─ Outline                ← an outline whose name doesn't match the story's
│   └─ The Ferryman
├─ 📘 Saltmarsh               planned: only an Outline
├─ 🌍 The Drowned Coast       world
│   ├─ Setting overview
│   ├─ Characters/  Places/  Factions/  Religion/  Language/
└─ 📁 Notes                   inbox of short drafts and ideas
```

### SQLite (local) — first sketch

- `workspaces` (id, name, created_at)
- `docs` (id, workspace_id, kind: `workspace` | `content`, created_at)
- `doc_snapshots` (doc_id, frontiers, blob, created_at): the **latest** compacted state, one row per doc. A Loro snapshot already contains history, so older snapshots would only duplicate it.
- `doc_updates` (doc_id, seq, blob, created_at): incremental updates since that snapshot. Compaction writes a new snapshot and deletes these in one transaction.

Every row carries a workspace scope, either directly or through its doc, from day one.

---

## Editor approach (hidden Markdown)

The Milestone 0 spike proved this approach; it is now `apple/EditorKit`, whose README describes how it works.

- **Paragraph-level reveal.** When the cursor enters a paragraph, all of its markers become visible. When it leaves, they're hidden again.
  - The cursor never sits among invisible characters, so arrow keys never feel "stuck".
  - Restyling touches only the old and new paragraphs.
- **Scan, then style.**
  - `MarkdownScanner` returns spans for a paragraph: `(kind, content_range, marker_ranges)`, all in **UTF-16** offsets.
  - `MarkdownStyler` applies attributes (fonts, sizes, colour) and tags the marker ranges as hidden.
- **Hiding.** TextKit 1: the `NSLayoutManager` delegate turns hidden characters into control characters with zero advancement.
  - Revealing markers must not rewrap the paragraph. `ColumnTextContainer` widens each line that has visible markers into the right margin, by exactly the markers' width. It relies on CoreText breaking lines where TextKit does, so `WrapStabilityTests` guards it across window widths.
- **v1 syntax** (full rules in [docs/MARKDOWN.md](docs/MARKDOWN.md)):
  - Headings
  - *Italic*, **bold**
  - Block quotes
  - Scene breaks: `***` rendered as a centred ornament
  - Later: links, lists, comments/annotations
- **CRDT binding:**
  - `NSTextStorage` edits become Loro UTF-16 insert/delete calls.
  - Remote or programmatic changes are applied back to text storage.
  - Use Loro cursors to keep the selection stable.
  - Undo: `NSUndoManager` is fine while there's one writer. Once sync can change text underneath it, switch to Loro's `UndoManager`, which only undoes local changes.

---

## Milestones

### 0. Editor spike ✅
- `NSTextView` over a plain `String`, with hidden markers and paragraph reveal for headings, emphasis, block quotes and scene breaks.
- **Outcome:** TextKit 1 (see Key decisions). The spike's `EditorKit` is kept and becomes the real editor in Milestone 3. It is no longer throwaway.

### 1. Rust ↔ Swift bridge ✅
- Rust crate with UniFFI, built as an xcframework (`uniffi-bindgen` + `xcodebuild -create-xcframework`).
- Swift calls a trivial core function.
- Build script you can run from Xcode or the CLI.

### 2. Storage ✅
- Core API conventions settled as written above: `CoreError`, `Store` and `Document` objects, async exports for anything that touches the disk.
- One SQLite file holds every workspace (`Store.open(path:)`). A core-owned worker thread owns the connection; every query is a job sent to it, so work happens in the order it was asked for.
- Content docs are a `LoroText` named `content`. `Document.splice(start:deleteLen:insert:)` takes UTF-16 positions, like `NSTextStorage.replaceCharacters(in:with:)`.
- **Autosave is a throttle, not a debounce:** unsaved edits are written at most 1 s after the first one, so continuous typing still saves every second. Each save appends one Loro update covering everything since the last save.
- **Compaction:** once a doc has 100 updates (checked after each save, and on load), they're folded into a new snapshot in one transaction. This answers the compaction open question for now.
- Dropping a `Document` hands its unsaved changes to the worker; `Store.flush()` saves everything now and is what the app calls before quitting.
- Opening a document that's already open returns the same underlying doc, so two copies never save competing edits.
- Each workspace gets a `workspace` doc row now; Milestone 4 fills it with the tree.

### 3. Editor ↔ LoroText ✅
- **Xcode app target**, generated by XcodeGen from `apple/project.yml`. The core is built by a `SolitudeCore` *framework target* whose first phase runs `build-core.sh`, which compiles the generated bindings and links the static library. The app depends on that target, so it never compiles against missing or stale bindings. This replaces the Aggregate target / pre-action idea: an Aggregate target has no ordering against a package build, and a SwiftPM binary target must exist before Xcode even resolves the package. Verified from a fresh copy (one build succeeds), and a new core export reaches the app in one build. The `SolitudeCore` package stays for `swift test` of the bridge.
- **`EditorKit`** is now `apple/EditorKit`, a local package in Swift 6 mode (`@MainActor` controller, styler and text view; isolated delegate conformances). It knows nothing of the core: the app connects it through `EditorBacking`. Added: backslash escapes, `\n`-only line endings for every way text gets in (in `shouldChangeText`, so paste in any pasteboard type, drop, services and ⌃↩ are all covered), and unit tests for `adjust()` and selection transforms.
- **Binding** (`DocumentBinding` in the app): each `NSTextStorage` character edit becomes one `Document.splice`. Every `EditingTests` step also checks a backing kept in step by those reports matches the view.
- **Programmatic changes.** Each `Document` handle tags its commits with its own origin, and `Document.setListener` reports changes from *other* handles (another window now, sync later) synchronously, as UTF-16 edits. Loro's Rust events count Unicode scalars (UTF-16 only in its WASM build), so the core keeps a mirror of the text per listener to convert deletions. Loro may send a replacement as insert+delete in either order; adjacent ops merge into one edit.
- **Selection stability** comes from transforming the selection through those edits (`EditorController.apply`), not from Loro cursors: the edits are exact, so cursors aren't needed until a whole new state arrives at once (e.g. restoring a revision). Applying outside edits clears undo, since `NSUndoManager` positions no longer line up. Loro's `UndoManager` replaces it when sync lands.
- The app opens the first document of the first workspace (`Store.documents`), creating both if needed, and flushes on quit.
- **Done:** the feel checklist in `apple/EditorKit/README.md` passes in the app, by hand and (for the automated items) against Loro-backed text in `SolitudeTests`.

### 4. Project structure ✅
- Workspace doc with the `nodes` `LoroTree`, opened as a `WorkspaceTree` handle that saves itself like a `Document`. The core enforces the [domain model](#domain-model) rules, so the UI can't build a tree they forbid.
- Content docs that predate the tree (Milestone 3's) are adopted as top-level documents, so no text is left unreachable.
- Sidebar: an `NSOutlineView` in the SwiftUI split view, like the editor. SwiftUI's `List` can't drag between levels of a tree.
- Create, rename, delete, drag to reorder and to move between parents.
- `in_manuscript` toggle, and a project's world link.
- **Built:** the core tree with its rules (Rust tests and a bridge test), and the sidebar: create with ⌘N / ⇧⌘N / the + menu / the context menu, inline rename (Return), delete with confirmation (⌘⌫), drag and drop, manuscript and world items in the context menu. Out-of-manuscript nodes inside a project are dimmed. Expanded rows and the selection survive relaunch.
- **Done:** dragging (reordering, moving between parents, refused drops), the world submenu and the dimming checked by hand in the app.

### 5. Export & compile ✅
- Project → folder of `.md` files with frontmatter (id, kind, order, in_manuscript).
- Manuscript → single compiled `.md`.
- Both write standard CommonMark, following the export rules in [docs/MARKDOWN.md](docs/MARKDOWN.md).
- (Later) pandoc for docx/ePub.
- **Built:** File → Export Manuscript… (⇧⌘E) and Export Project as Files…, for the open or selected project; both are in the context menu too, where worlds and folders can also be exported as files. The formats are in [docs/MARKDOWN.md](docs/MARKDOWN.md#exported-files).
  - Exporting files always makes a new folder, numbered if the name is taken, so it never overwrites an earlier export. A manuscript replaces the file chosen in the save panel only once the new one is complete.
  - A document that can't be read is reported and left out of an export as files, but stops a manuscript export, since a gap in a book is easy to miss.
  - Folders have no file of their own, so `order` runs across the whole export. A project's world link isn't exported.

### 6. Import from Obsidian + Longform
- Read a vault into a workspace, following the import rules in [docs/MARKDOWN.md](docs/MARKDOWN.md) and the [example mapping](#example-an-obsidian-writing-vault-mapped):
  - A Longform project folder (index file plus scene files) becomes a project. Scenes listed in the index are in the manuscript, in that order; other files are not. A `format: single` file becomes a project with one document.
  - Outlines are moved into their project, out of the manuscript and first. The import asks which project each outline belongs to (names don't always match), and an outline with no project becomes a project of its own.
  - A worldbuilding folder becomes a world, its subfolders kept as folders.
  - Any other folder is imported as a folder.
- Needs user-granted folder access (security-scoped bookmarks) if the app is sandboxed. It isn't, so this waits until it is.
- **Built:** File → Import Obsidian Vault…. The core reads the vault (`scan_vault`) and the app asks what each top-level folder is (folder, world or outlines, with guesses: a folder named Outlines holds outlines, and one of subfolders with no stories is a world) and which project each outline goes in (a project with the same name is preselected). `WorkspaceTree.import_vault` then writes every content doc in one SQLite transaction and every node in one tree commit, at the end of the top level; if it fails, nothing is left behind.
  - Vault folders are kept as folders, in Obsidian's order (folders first, then by name, numbers by value). Hidden files (`.obsidian`, `.git`) are skipped silently; anything else that isn't Markdown is skipped with a warning in the summary.
  - A Longform project's title comes from its index; the index file itself is only imported if it has text. Indented (nested) scenes are flattened, in order. A listed scene that isn't found is reported. Files in the project folder that aren't scenes are kept, out of the manuscript.
  - One outline in a project is titled "Outline"; several keep their names. Outlines without a project become projects next to the others (in the folder that holds the most projects).
  - A Longform project inside a world (or another project) is imported as plain documents, with a warning.
  - Frontmatter other than Longform's (such as wiki.js `title:` and dates) is dropped, per the import rules.
- **Done when the real novel lives in Solitude and gets written in daily.**

### 7. Writing niceties ✅
- **Word counts**, computed in the core from the `LoroText` (rules in [docs/MARKDOWN.md](docs/MARKDOWN.md#word-counts)). The open document's is under the editor; a manuscript's total is at the top of the sidebar while its project is open (Milestone 8). They were tried on every row of the tree first, where they read as the number of items inside.
  - Counts aren't stored. All are worked out at launch (300 chapters of 3,600 words took 31 ms in a release build), and the open document's again as it's edited (about 60 µs), at most five times a second.
- **Session goal**, set in Settings and shown at the bottom of the sidebar only when there is one. A session starts when the app opens (or right-click the goal → Start New Session). It counts words added less words cut, across every document; imported words don't count.
- **Focus:** full screen (SwiftUI's single `Window` scene doesn't allow it by itself; see `FullScreenEnabler`), and typewriter scrolling (View menu, ⌥⌘T, off by default), which keeps the line being written halfway down the window. Dimming everything but the current paragraph was already part of the look; it can be turned off in Settings, which puts all the text in full strength.
- **Previous and next chapter** buttons under the editor, and in the Go menu (⌥⌘← and ⌥⌘→). They follow manuscript order within the project, through folders, and are hidden for documents outside a manuscript.
- **Theme and typography** in Settings: light, dark or system; text size, line height and column width. Changes apply to the open document straight away.
- Not built: project goals. Add them if real use asks for them.
- **Done early:** the legacy app's look. Libre Baskerville (bundled, OFL), muted body text with the paragraph holding the cursor in full strength and a rule in its left margin, tinted dialogue, line height 1.75 and the old heading sizes, and a "Write something…" hint in an empty document. Colours have light and dark values (`EditorColors`).

### 8. Project view, with its world ✅
- The whole tree is for organising; an open project is for writing one story. Open one by double-clicking it, or with Open Project (context menu, or Go menu ⌥⌘↓). **All Writing**, at the top of the sidebar (⌥⌘↑), goes back.
- An open project fills the sidebar with three sections: **Manuscript**, **Outlines & Notes** (what's in the project but not its manuscript), and its **linked world**, if it has one. World documents still live in their world; opening one doesn't move it.
- Dragging between the first two sections puts a document in the manuscript or takes it out. A new document made next to a note is a note.
- The project stays open across launches, and each project reopens at the document it was left on. Selecting anything outside the project (a new project, say) goes back to the whole tree.
- Changing which world a project links to, and dragging in or out of the project, is done in the whole tree.
- Later, if only some of a world's material matters to a project: let the project pin entries (a list of `doc_id`s) instead of showing everything.

### Restore a backup ✅
- **Built:** File → Restore Backup… and Settings → Backups → Restore a Backup… list the backups, newest first. Restoring saves and backs up the writing as it is (`Solitude <date> before restore.db`, kept 30 days whatever else is pruned), writes a request next to the store (`solitude.db.restore`), and quits once the sheet has closed (macOS won't quit with a sheet open). A small shell waits for the app to exit and opens it again.
  - At launch, before the store opens, `PendingRestore` copies the backup next to the store, removes the old `-wal`/`-shm` (SQLite would replay them onto the backup), and renames the copy over the store. A request is tried once: if it fails, the store is left as it was and the error is shown.

---

## Later

- **History UI:** browse and restore revisions via Loro history.
- **Scheduled backup export** to a folder or git repo.
- **Server:**
  - Rust (axum).
  - Per-doc update log plus snapshots.
  - WebSocket live relay, HTTP catch-up after time offline.
  - Postgres, or SQLite + Litestream if self-hosted.
- **Auth & workspaces:**
  - Passkeys or magic links, or delegate to an OIDC provider.
  - Membership checked per doc. The server doesn't need to understand content.
- **End-to-end encryption (optional):** feasible because the server only relays blobs. Trade-off: no server-side search and no public share links.
- **Web client:** Rust core compiled to WASM, plus a CodeMirror 6 binding to `LoroText`.

---

## Open questions

- Compaction policy: every 100 updates for now (Milestone 2). Revisit if snapshots of long chapters get slow to write.
- How much Loro history to retain, and whether to offer "named versions" (e.g. "Draft 2").
- Whether import should read exported frontmatter. Text round-trips, but importing an exported project makes a plain folder, in name order: the order, the manuscript flags and the project itself are lost.
- Collaboration with other people: is it ever wanted, or is this single-user multi-device only?
