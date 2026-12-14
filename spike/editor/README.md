# Editor spike (Milestone 0)

No longer throwaway: `EditorKit` moves into the app in Milestone 3 (see PLAN.md). The Markdown it handles is specified in [docs/MARKDOWN.md](../../docs/MARKDOWN.md).

Tests whether hidden Markdown with paragraph-level reveal feels right in an AppKit `NSTextView` on **TextKit 1**.

```sh
swift run EditorSpike              # sample text
swift run EditorSpike ~/chapter.md # a real file (read-only; nothing is saved)
swift test                         # scanner tests
open Package.swift                 # open in Xcode
```

## How it works

- `MarkdownScanner` turns one paragraph into spans `(kind, content, markers)` in UTF-16 offsets. It implements [docs/MARKDOWN.md](../../docs/MARKDOWN.md) and stays in Swift (see PLAN.md, Key decisions).
- `MarkdownStyler` applies fonts and colours. Outside the active paragraph it tags markers with `.solitudeHidden`. Inside the active paragraph it shows them dimmed.
- `ColumnTextContainer` keeps line breaks the same when a paragraph is revealed. Each line with visible markers is widened by exactly the width of those markers, so they extend into the right margin instead of pushing words to the next line. `WrapStabilityTests` checks this at many window widths. Limitation: if the window is so narrow that the right margin is under about 40pt, a line with many markers can still wrap.
- `EditorController` is the layout-manager delegate. It gives hidden characters null glyphs in `shouldGenerateGlyphs`, so they take no space. After each edit or selection change it restyles only the edited paragraphs, the paragraph that was revealed, and the one being revealed.

## Feel checklist

- [ ] Typing inside `**bold**` and `*italic*` feels normal. Markers appear and disappear only as you move between paragraphs.
- [ ] Up and down arrows into a hidden paragraph: where does the caret land after the reveal shifts the text?
- [ ] Clicking into a hidden paragraph: does the reveal jump the text under the mouse too much?
- [ ] Left and right arrows never feel stuck.
- [ ] Double-click a word, drag-select across paragraphs, and Shift-arrow selection.
- [ ] Undo and redo after typing, pasting and deleting markers. Styling stays correct.
- [ ] IME: Japanese (Kana) input in a paragraph with emphasis, plus emoji picker (⌃⌘Space) and accent hold (press and hold `e`).
- [ ] Headings, the `> quote` and the scene break `***` look right hidden and revealed.
- [ ] Performance: paste a full chapter and type at the end.
- [ ] Spellcheck underlines and the find bar (⌘F) still work.
