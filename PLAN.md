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
| Business logic | Rust core library | Owns storage, CRDT, parsing, export, word counts. Later: sync client. |
| Swift/Rust bridge | UniFFI | Built into an xcframework. Swift never talks to Loro directly. |
| CRDT | [Loro](https://loro.dev) | Text CRDT for content, movable tree for structure, history for revisions. |
| Content model | Markdown text in a `LoroText` | Not rich-text marks, not a block tree. Export is trivial. |
| Markdown display | Hidden syntax, revealed for the paragraph containing the cursor | Bear / Obsidian Live Preview feel, but reveal is paragraph-level. |
| Parser | `pulldown-cmark` in Rust | Returns style spans to Swift. Re-parse only the edited paragraph. |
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
│  - Applies style spans, hides markers        │
└───────────────┬──────────────────────────────┘
                │ UniFFI (UTF-16 positions across the boundary)
┌───────────────▼──────────────────────────────┐
│ Rust core                                    │
│  - Loro docs (workspace + per-document)      │
│  - SQLite persistence                        │
│  - Markdown parsing → style spans            │
│  - Export / compile, word counts             │
│  - (later) sync client                       │
└──────────────────────────────────────────────┘
```

### Loro document layout

- **One workspace doc per workspace.** It holds the structure and metadata:
  - a `LoroTree` of nodes (project, folder, chapter, scene, note)
  - per-node metadata: title, kind, `in_manuscript`, word-count goal, timestamps
- **One content doc per writable node.** It holds a single `LoroText` of Markdown.
  - This keeps sync and load granular, so you don't load a whole novel to open one scene.

### Domain model

- **Workspace** contains **Projects**. A project is a tree of nodes.
- Node kinds: `folder`, `chapter`, `scene`, `note`.
- `in_manuscript` flag: tree order plus this flag defines the manuscript (Longform-style).
- **Compile** joins manuscript nodes, in order, into one document. Export it to Markdown, and later docx/ePub via pandoc.

### SQLite (local) — first sketch

- `workspaces` (id, name, created_at)
- `docs` (id, workspace_id, kind: `workspace` | `content`, created_at)
- `doc_snapshots` (doc_id, version, blob, created_at): periodic compacted state
- `doc_updates` (doc_id, seq, blob, created_at): incremental updates since the last snapshot

Every row carries a workspace scope, either directly or through its doc, from day one.

---

## Editor approach (hidden Markdown)

- **Paragraph-level reveal.** When the cursor enters a paragraph, all of its markers become visible. When it leaves, they're hidden again.
  - The cursor never sits among invisible characters, so arrow keys never feel "stuck".
  - Restyling touches only the old and new paragraphs.
- **Rust parses, Swift styles.**
  - The core returns spans for a paragraph: `(kind, content_range, marker_ranges)`, all in **UTF-16** offsets.
  - Swift applies attributes (fonts, sizes, colour) and hides the marker ranges.
- **Hiding characters is the main technical risk.**
  - TextKit 1: hide glyphs via the `NSLayoutManager` delegate (`shouldGenerateGlyphs`, null glyph property). Well-trodden.
  - TextKit 2: the hiding story is less clear. Read **STTextView** before deciding.
  - Note: accessing `NSTextView.layoutManager` silently downgrades the view to TextKit 1.
  - Fallback hack (prototype only): zero-width font plus clear colour.
- **v1 syntax:**
  - Headings
  - *Italic*, **bold**
  - Block quotes
  - Scene breaks: `***` rendered as a centred ornament
  - Later: links, lists, comments/annotations
- **CRDT binding:**
  - `NSTextStorage` edits become Loro UTF-16 insert/delete calls.
  - Remote or programmatic changes are applied back to text storage.
  - Use Loro cursors to keep the selection stable.

---

## Milestones

### 0. Editor spike (Swift only, throwaway)
- `NSTextView` over a plain `String`.
- Hidden markers plus paragraph reveal working for headings, italic, bold.
- **Decide TextKit 1 vs TextKit 2.**
- Done when typing, arrow keys, selection, undo, and IME all feel right.

### 1. Rust ↔ Swift bridge ✅
- Rust crate with UniFFI, built as an xcframework (`uniffi-bindgen` + `xcodebuild -create-xcframework`, or `cargo-swift`).
- Swift calls a trivial core function.
- Build script you can run from Xcode or the CLI.

### 2. Storage
- SQLite schema above, via `rusqlite`.
- Create, load and save Loro docs (snapshot plus updates, periodic compaction).
- Debounced autosave, with persistence off the main thread.
- UUIDv7 IDs; workspace scoping everywhere.

### 3. Editor ↔ LoroText
- Wire the spike's editor to a content doc through the core.
- UTF-16 positions end-to-end.
- Move parsing into Rust (`pulldown-cmark` → UTF-16 spans).
- Selection stays stable through programmatic changes.

### 4. Project structure
- Workspace doc with `LoroTree`.
- SwiftUI sidebar: projects → folders/chapters/scenes/notes.
- Create, rename, delete, drag-to-reorder.
- `in_manuscript` toggle.

### 5. Export & compile
- Project → folder of `.md` files with frontmatter (id, kind, order, in_manuscript).
- Manuscript → single compiled `.md`.
- (Later) pandoc for docx/ePub.

### 6. Import from Obsidian + Longform
- Read a Longform project (index file plus scene files) into a Solitude project.
- **Done when the real novel lives in Solitude and gets written in daily.**

### 7. Writing niceties
- Word counts (per node, per manuscript, per session).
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

- TextKit 1 vs TextKit 2 (answered by milestone 0).
- Compaction policy: when to snapshot versus keep appending updates.
- How much Loro history to retain, and whether to offer "named versions" (e.g. "Draft 2").
- Frontmatter format for export, and how faithfully it should round-trip on re-import.
- Collaboration with other people: is it ever wanted, or is this single-user multi-device only?
