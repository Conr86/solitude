# EditorKit

The editor: hidden Markdown with paragraph-level reveal, in an AppKit `NSTextView` on **TextKit 1**. Started as the Milestone 0 spike. The Markdown it handles is specified in [docs/MARKDOWN.md](../../docs/MARKDOWN.md).

```sh
swift test   # scanner, range, wrap and editing tests
```

To use it, run the app (see the top-level README). EditorKit doesn't know about the core: the app gives `EditorController` an `EditorBacking` that receives every edit, and calls `apply(_:)` with changes made elsewhere.

## How it works

- `MarkdownScanner` turns one paragraph into spans `(kind, content, markers)` in UTF-16 offsets. It implements [docs/MARKDOWN.md](../../docs/MARKDOWN.md) and stays in Swift (see PLAN.md, Key decisions).
- `MarkdownStyler` applies fonts and colours. Outside the active paragraph it tags markers with `.solitudeHidden`. Inside the active paragraph it shows them dimmed.
- `ColumnTextContainer` keeps line breaks the same when a paragraph is revealed. Each line with visible markers is widened by exactly the width of those markers, so they extend into the right margin instead of pushing words to the next line. `WrapStabilityTests` checks this at many window widths. Limitation: if the window is so narrow that the right margin is under about 40pt, a line with many markers can still wrap.
- `EditorController` is the layout-manager delegate. It reports each character edit to its `backing`, and `apply(_:)` takes outside edits without echoing them, moving the selection with its text.
- It also gives hidden characters null glyphs in `shouldGenerateGlyphs`, so they take no space. After each edit or selection change it restyles only the edited paragraphs, the paragraph that was revealed, and the one being revealed.
- `EditorSettings` holds what the user can change (text size, line height, column width, typewriter scrolling, highlighting the current paragraph). Setting `EditorController.settings` restyles the open text.
- Typewriter scrolling overrides `scrollRangeToVisible`, which AppKit calls after typing and caret movement but not after a click, so clicking never moves the text under the mouse. The space above and below the text grows to half the window's height, so the first and last lines can be centred too.

## Feel checklist

`EditingTests` drives the text view through typing, deleting, splitting and joining paragraphs, pasting, undo and redo, IME composition and emoji. After each step it checks that the styling matches what styling the same text from scratch would give. It also checks that typing at the end of a pasted ~200-paragraph chapter stays under a few milliseconds a keystroke. The engine behind these items is covered there:

- [x] Typing inside `**bold**` and `*italic*` keeps styling correct.
- [x] Undo and redo after typing, pasting and deleting markers. Styling stays correct.
- [x] IME commit (marked text) and emoji / surrogate pairs restyle correctly.
- [x] Performance: paste a full chapter and type at the end.

These depend on feel and have to be checked by hand, in the app:

- [x] Markers appear and disappear only as you move between paragraphs, and that feels calm rather than jumpy.
- [x] Up and down arrows into a hidden paragraph: where does the caret land after the reveal shifts the text?
- [x] Clicking into a hidden paragraph: does the reveal jump the text under the mouse too much?
- [x] Left and right arrows never feel stuck.
- [x] Double-click a word, drag-select across paragraphs, and Shift-arrow selection.
- [x] IME by hand: Japanese (Kana) input in a paragraph with emphasis, the emoji picker (⌃⌘Space) and accent hold (press and hold `e`).
- [x] Headings, the `> quote` and the scene break `***` look right hidden and revealed.
- [x] Spellcheck underlines and the find bar (⌘F) still work.
