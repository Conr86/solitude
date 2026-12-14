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
| UI | Swift: SwiftUI for app chrome, AppKit `NSTextView` for the editor | SwiftUI `TextEditor` is too limited for the styling and CRDT binding we need. |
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
│  - SwiftUI: sidebar, project tree, settings  │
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
  - a `LoroTree` of nodes (project, folder, chapter, scene, note)
  - per-node metadata: title, kind, `in_manuscript`, word-count goal, timestamps
  - Loro assigns tree nodes their own IDs (peer + counter). They are not UUIDv7. Each writable node's metadata stores its content doc's UUIDv7 `doc_id`, and that is the ID used everywhere outside the tree.
- **One content doc per writable node.** It holds a single `LoroText` of Markdown.
  - This keeps sync and load granular, so you don't load a whole novel to open one scene.
- **Peer IDs.** Never reuse a Loro peer ID on two devices. If two peers share an ID, their edits corrupt each other. Default: a fresh random peer ID each time a doc is loaded. Only persist one per device if version vectors grow enough to matter.

### Domain model

- **Workspace** contains **Projects**. A project is a tree of nodes.
- Node kinds: `folder`, `chapter`, `scene`, `note`.
- `in_manuscript` flag: tree order plus this flag defines the manuscript (Longform-style).
- **Compile** joins manuscript nodes, in order, into one document. Export it to Markdown, and later docx/ePub via pandoc.

### SQLite (local) — first sketch

- `workspaces` (id, name, created_at)
- `docs` (id, workspace_id, kind: `workspace` | `content`, created_at)
- `doc_snapshots` (doc_id, frontiers, blob, created_at): the **latest** compacted state, one row per doc. A Loro snapshot already contains history, so older snapshots would only duplicate it.
- `doc_updates` (doc_id, seq, blob, created_at): incremental updates since that snapshot. Compaction writes a new snapshot and deletes these in one transaction.

Every row carries a workspace scope, either directly or through its doc, from day one.

---

## Editor approach (hidden Markdown)

The Milestone 0 spike (`spike/editor`) proved this approach. Its README describes how it works.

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

### 3. Editor ↔ LoroText
- **Create the Xcode app target**, and fix how it builds the core. Xcode builds package dependencies *before* the app target's own Run Script phases. So the README's Run Script approach can't work as written: on a fresh clone SolitudeCore won't resolve (its xcframework doesn't exist yet), and after a core change it compiles against stale bindings. Run `build-core.sh` from an Aggregate target that the app depends on, or from a scheme pre-action, and verify it from a fresh clone.
- **Promote `EditorKit`** from `spike/editor` into the app:
  - Swift 6 language mode; `@MainActor` on `EditorController`, the styler and the text view.
  - Unit tests for `EditorController.adjust()` (range shifting after edits).
  - Backslash escapes in `MarkdownScanner`, per the dialect spec.
  - Normalise line endings on paste, per the dialect spec.
- Wire the editor to a content doc through the core.
- UTF-16 positions end-to-end. Check which index unit Loro's Rust diff events use, and convert inside the core.
- Selection stays stable through programmatic changes.
- **Done when** the spike README's feel checklist passes in the real app, against Loro-backed text.

### 4. Project structure
- Workspace doc with `LoroTree`.
- SwiftUI sidebar: projects → folders/chapters/scenes/notes.
- Create, rename, delete, drag-to-reorder.
- `in_manuscript` toggle.

### 5. Export & compile
- Project → folder of `.md` files with frontmatter (id, kind, order, in_manuscript).
- Manuscript → single compiled `.md`.
- Both write standard CommonMark, following the export rules in [docs/MARKDOWN.md](docs/MARKDOWN.md).
- (Later) pandoc for docx/ePub.

### 6. Import from Obsidian + Longform
- Read a Longform project (index file plus scene files) into a Solitude project, following the import rules in [docs/MARKDOWN.md](docs/MARKDOWN.md).
- Needs user-granted folder access (security-scoped bookmarks) if the app is sandboxed.
- **Done when the real novel lives in Solitude and gets written in daily.**

### 7. Writing niceties
- Word counts (per node, per manuscript, per session), computed in the core from the `LoroText`. Don't count Markdown markers as words: `# Chapter One` is two words, and a lone `***` is zero.
- Session and project goals.
- Focus / typewriter mode.
- Light/dark themes and typography settings.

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
- Frontmatter format for export, and how faithfully it should round-trip on re-import.
- Collaboration with other people: is it ever wanted, or is this single-user multi-device only?
