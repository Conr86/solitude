# Solitude Markdown

The Markdown dialect that Solitude stores, displays, imports and exports. It is the contract between the editor (`MarkdownScanner`), import, export and word counts. If they disagree, this document wins: fix the code or change this document, never neither.

The design goal: a **line-oriented subset of CommonMark**. The editor can style any line on its own, without looking at its neighbours, and export can turn any document into CommonMark that renders the same way in Obsidian, pandoc or GitHub.

## Stored text

- Line endings are `\n` only. Import and paste convert `\r\n`, `\r`, U+2028 and U+2029 to `\n`. In the editor, so does every other way text gets in (drop, services, ⌃↩).
- All positions, in the editor and across the Swift/Rust bridge, are **UTF-16 code unit** offsets.
- Typographic characters (curly quotes, em dashes, ellipses) are stored as typed. There is no SmartyPants-style conversion on export.

## Blocks

**One line is one block.** A single `\n` ends a block. This matches the editor (`NSString` paragraphs) and the writer-app convention (iA Writer, Ulysses, Bear): Enter starts a new paragraph.

Blank lines are allowed and kept, but mean nothing. Spacing between paragraphs comes from styling, not from blank lines. Typing Enter twice still makes one; pasting doesn't (see [Paste](#paste)).

A line is one of these, checked in order:

| Block | Syntax | Notes |
|---|---|---|
| Scene break | Three or more of the same character, `*`, `-` or `_`, optionally separated by spaces or tabs, and nothing else | `***` is canonical. Shown as a centred ornament. |
| Heading | 1–6 `#`, then a space or the end of the line | Must start at column 0. `#hashtag` is a paragraph. Closing `#`s are literal text. |
| Block quote | `>` followed by an optional space | One level only. `>>` is a quote whose text starts with `>`. |
| Paragraph | Anything else | |

Not supported, and stored and shown as plain paragraph text: setext headings (`===` / `---` underlines), indented code, fenced code, lists, tables, HTML, link reference definitions. Lists and links are planned (see PLAN.md); when they arrive, they are added here first.

## Inline

Inline styles live inside one block and **never cross a line**.

| Style | Syntax |
|---|---|
| Italic | `*text*` or `_text_` |
| Bold | `**text**` or `__text__` |
| Bold italic | `***text***` or `___text___` |

Rules:

1. An opening run is 1–3 of the same delimiter character, followed by a non-whitespace character.
2. The closing run is the next run of **exactly the same length and character**, preceded by a non-whitespace character. Content must be non-empty.
3. `_` never opens or closes inside a word: `snake_case_words` stay plain. `*` may: `un*frigging*believable` is italic.
4. Bold and italic nest inside each other (`**bold *italic* bold**`, `*italic **bold** italic*`). Bold italic (`***`) does not contain further emphasis.
5. A run that is never closed is literal text, shown as typed.
6. A backslash before `*`, `_`, `#`, `>` or `\` makes that character literal, and the backslash is a hidden marker.

This is deliberately simpler than CommonMark's delimiter rules. Every document is still valid CommonMark, and for the text writers actually type it renders the same way. Known differences are edge cases like `**a*b**`, which this dialect leaves plain.

## Display

- Markers (the characters in the syntax above, plus the heading and quote prefixes) are hidden, except in the paragraph containing the selection.
- Scene break characters are never hidden. They are restyled instead.

## Word counts

A word is a run of text with at least one letter or digit in it. Words are separated by whitespace and by dashes (`—` or `--`), so `the tide—it turned` is four words.

No marker is a letter or a digit, so markers never count: `# Chapter One` is two words, `***` is none, and `un*frigging*believable` is one.

## Export (to CommonMark)

Export turns the line model into standard CommonMark. It is lossless in meaning:

- Non-empty blocks are separated by exactly one blank line. Blank lines in the stored text are dropped.
- Consecutive quote lines become one block quote of separate paragraphs (`> a\n>\n> b`).
- A scene break is written as `***`, so a scene break after a paragraph can never be read as a setext heading.
- Leading spaces and tabs on paragraph lines are removed, so they can't be read as indented code. Trailing ones are removed from every line.
- An empty quote line (`>`) is dropped, like a blank line.
- Text that CommonMark would now take for a heading, quote or scene break, but this dialect doesn't, gets a backslash: `>> a` becomes `> \> a`, and `#` after leading spaces becomes `\#`.

Importing an exported document gives back the same text, apart from what's dropped above.

### Exported files

A project, world or folder is exported as a folder of `.md` files, one per document, with its folders kept. Each file is named after its document (characters that aren't safe in file names become `-`, and repeated names are numbered) and starts with YAML frontmatter:

| Key | Value |
|---|---|
| `id` | The document's ID |
| `kind` | `document` |
| `title` | Its title, exactly, since the file name may differ |
| `order` | Its place among all the exported documents, counted from 1 down the whole tree, so sorting by it gives reading order even across folders |
| `in_manuscript` | Whether it's part of the manuscript, taking the folders it's in into account |

### Compiled manuscript

A project's manuscript is exported as one file without frontmatter, its documents joined in order. There are two ways to show where one ends and the next begins:

- **Titles as headings** (the default): each folder, and each document that doesn't start with a heading of its own, gets its title as a heading. The level is its depth in the project: `#` at the top, `##` inside a folder.
- **No titles:** a scene break goes between two documents, unless there's already one there or the second starts with a heading. Empty documents are left out.

The documents' own headings are never changed.

## Paste

Pasted (or dropped) text of two or more non-blank lines is a small import, so it follows the import rules below: blank lines are dropped and trailing spaces and tabs are stripped. A line break at the start or end of the pasted text is kept, as one, so a paste can still start or end a paragraph. A single line is pasted as is, apart from its line endings.

## Import (from Obsidian / Markdown files)

Import keeps paragraphs as they looked in Obsidian, which shows a single newline as a line break (its default, with "Strict line breaks" off):

- **Every non-blank line becomes one block.** Consecutive lines are never merged, so paragraphs written without a blank line between them stay separate.
- Blank lines are removed, including a bare `>` between the paragraphs of a quote. Paragraph spacing comes from styling.
- Trailing spaces and tabs are stripped from every line. This removes the invisible two-space "hard break" at the end of a line.
- Line endings are normalised to `\n`. A missing final newline is fine.
- YAML frontmatter is read as metadata, not content.
- Anything unsupported (wikilinks, `==highlights==`, `%%comments%%`, callouts) is kept as literal text, so no words are lost.

Hard-wrapped files, where one paragraph is split across several lines, would import as one paragraph per line. If one ever needs importing, add an option to join consecutive lines with a space. Don't build it before then.
