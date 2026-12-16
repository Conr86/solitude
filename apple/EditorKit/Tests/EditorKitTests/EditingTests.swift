import AppKit
import XCTest
@testable import EditorKit

/// Stands in for the core's document: a string kept in step by the editor's reports.
@MainActor
final class FakeBacking: EditorBacking {
    let text: NSMutableString
    var reports = 0

    init(_ text: String) { self.text = NSMutableString(string: text) }

    func replaceCharacters(in range: NSRange, with string: String) {
        text.replaceCharacters(in: range, with: string)
        reports += 1
    }
}

/// Drives the text view the way a user would (typing, deleting, pasting, undo,
/// IME composition) and checks that incremental restyling always ends up where
/// a from-scratch styling of the same text and selection would, and that the
/// backing always holds the same text as the view.
@MainActor
final class EditingTests: XCTestCase {
    private var window: NSWindow!
    private var editor: EditorController!
    private var backing: FakeBacking!
    private var tv: EditorTextView { editor.textView }

    private func open(_ text: String) {
        editor = EditorController(text: text)
        backing = FakeBacking(text)
        editor.backing = backing
        tv.isRichText = false
        tv.allowsUndo = true
        tv.isAutomaticQuoteSubstitutionEnabled = false
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 800),
                          styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = tv
        tv.frame = NSRect(x: 0, y: 0, width: 1100, height: 800)
        window.makeFirstResponder(tv)
        tv.undoManager?.groupsByEvent = false
    }

    override func tearDown() async throws {
        window = nil
        editor = nil
        backing = nil
    }

    // MARK: - Actions (each is its own undo group)

    private func caret(_ loc: Int) { tv.setSelectedRange(NSRange(location: loc, length: 0)) }
    private func caret(after needle: String) {
        let r = (tv.string as NSString).range(of: needle)
        precondition(r.location != NSNotFound, "missing \(needle)")
        caret(NSMaxRange(r))
    }

    private func undoable(_ body: () -> Void) {
        tv.undoManager!.beginUndoGrouping()
        body()
        tv.undoManager!.endUndoGrouping()
    }

    private func type(_ s: String) {
        undoable { for ch in s { tv.insertText(String(ch), replacementRange: tv.selectedRange()) } }
    }

    private func backspace(_ n: Int = 1) {
        undoable { for _ in 0..<n { tv.deleteBackward(nil) } }
    }

    private func paste(_ s: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(s, forType: .string)
        undoable { tv.paste(nil) }
    }

    // MARK: - Invariant

    /// Compares every character's styling with a fresh controller's.
    private func assertConsistent(_ what: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(backing.text as String, tv.string, "\(what): backing out of step", file: file, line: line)
        let fresh = EditorController(text: tv.string)
        fresh.textView.setSelectedRange(tv.selectedRange())
        let a = tv.textStorage!, b = fresh.textView.textStorage!
        XCTAssertEqual(a.string, b.string, file: file, line: line)
        let keys: [NSAttributedString.Key] = [.font, .foregroundColor, .paragraphStyle, .kern,
                                              .solitudeHidden, .solitudeMarker]
        for i in 0..<a.length {
            for key in keys {
                let x = a.attribute(key, at: i, effectiveRange: nil) as? NSObject
                let y = b.attribute(key, at: i, effectiveRange: nil) as? NSObject
                if x != y {
                    let ctx = (a.string as NSString).paragraphRange(for: NSRange(location: i, length: 0))
                    XCTFail("\(what): \(key.rawValue) differs at \(i) in \"\((a.string as NSString).substring(with: ctx).prefix(50))\"",
                            file: file, line: line)
                    return
                }
            }
        }
    }

    // MARK: - Tests

    func testTypingInsideEmphasis() {
        open(sampleText)
        caret(after: "**bo")
        type("ld")
        assertConsistent("typed inside bold")
        caret(after: "*ita")
        type("XYZ")
        assertConsistent("typed inside italic")
    }

    func testCreatingAndBreakingMarkup() {
        open("Plain words here.\n\nSecond paragraph.\n")
        caret(after: "Plain ")
        type("**")
        assertConsistent("opened bold")
        caret(after: "words")
        type("**")
        assertConsistent("closed bold")
        backspace()
        assertConsistent("broke closing marker")
        caret(0)
        type("# ")
        assertConsistent("made heading")
        caret(after: "Second paragraph.")
        type("\n***\n")
        assertConsistent("typed scene break")
    }

    func testSplittingAndJoiningParagraphs() {
        open("One **two** three.\n\n> A quote with *emphasis*.\n")
        caret(after: "**two")
        type("\n")
        assertConsistent("split inside bold")
        backspace()
        assertConsistent("joined back")
        caret(after: "three.\n")
        backspace(2)
        assertConsistent("joined into quote")
    }

    func testUndoRedoKeepsStyling() {
        open(sampleText)
        caret(after: "**bo")
        type("ld")
        caret(after: "*ita")
        backspace(4) // deletes into the opening marker
        caret(0)
        paste("## Pasted *heading*\n\nAnd a **paragraph**.\n\n")
        assertConsistent("after edits")

        let um = tv.undoManager!
        var steps = 0
        while um.canUndo {
            um.undo()
            steps += 1
            assertConsistent("undo \(steps)")
        }
        XCTAssertEqual(tv.string, sampleText)
        XCTAssertEqual(steps, 3)
        while um.canRedo {
            um.redo()
            assertConsistent("redo")
        }
    }

    func testIMECompositionDoesNotRestyleUntilCommit() {
        open("Some *emphasis* here.\n\nNext.\n")
        caret(after: "Some ")
        undoable {
            tv.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0), replacementRange: tv.selectedRange())
            tv.setMarkedText("かん", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
            tv.setMarkedText("漢", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
            XCTAssertTrue(tv.hasMarkedText())
            tv.insertText("漢", replacementRange: tv.markedRange())
        }
        XCTAssertFalse(tv.hasMarkedText())
        XCTAssertEqual(tv.string, "Some 漢*emphasis* here.\n\nNext.\n")
        assertConsistent("after commit")
    }

    func testEmojiAndSurrogatePairs() {
        open("A *line* with 👩‍💻 emoji.\n\nNext.\n")
        caret(after: "with ")
        type("🎉")
        assertConsistent("typed emoji")
        caret(after: "🎉")
        backspace()
        assertConsistent("deleted emoji")
        XCTAssertEqual(tv.string, "A *line* with 👩‍💻 emoji.\n\nNext.\n")
    }

    func testPasteChapterThenTypeAtEnd() {
        open("")
        let chapter = String(repeating: sampleText + "\n", count: 40) // ~200 paragraphs
        paste(chapter)
        assertConsistent("pasted chapter")
        caret((tv.string as NSString).length)
        let lm = tv.layoutManager!
        lm.ensureLayout(for: tv.textContainer!)

        let start = Date()
        undoable {
            for ch in "The end, typed at the end of a long chapter." {
                tv.insertText(String(ch), replacementRange: tv.selectedRange())
                lm.ensureLayout(forCharacterRange: tv.selectedRange())
            }
        }
        let perKey = Date().timeIntervalSince(start) / 44
        XCTAssertLessThan(perKey, 0.008, "per-keystroke cost \(perKey * 1000)ms")
        assertConsistent("typed at end")
    }

    // MARK: - Line endings

    func testPasteAndLineBreaksStoreOnlyNewlines() {
        open("Start.\n")
        caret(after: "Start.")
        paste("\r\nWindows\r\nlines\rold Mac\u{2028}separator\u{2029}end")
        XCTAssertEqual(tv.string, "Start.\nWindows\nlines\nold Mac\nseparator\nend\n")
        assertConsistent("pasted mixed line endings")
        undoable { tv.insertLineBreak(nil) }
        XCTAssertEqual(tv.string, "Start.\nWindows\nlines\nold Mac\nseparator\nend\n\n")
        assertConsistent("inserted line break")
        tv.undoManager!.undo()
        tv.undoManager!.undo()
        XCTAssertEqual(tv.string, "Start.\n")
        assertConsistent("undid paste")
    }

    func testPastedMarkdownDropsBlankLines() {
        open("Before.\nAfter.\n")
        caret(after: "Before.\n")
        paste("# Chapter  \n\nIt was *dark*.\t\n\n\n> A quote.\n\n")
        XCTAssertEqual(tv.string, "Before.\n# Chapter\nIt was *dark*.\n> A quote.\nAfter.\n")
        assertConsistent("pasted Obsidian-style Markdown")
        // A single line is pasted as is, trailing space and all.
        caret(after: "Before.")
        paste(" and more ")
        XCTAssertTrue(tv.string.hasPrefix("Before. and more \n"))
        // Typing Enter twice still makes a blank line.
        type("\n\n")
        XCTAssertTrue(tv.string.hasPrefix("Before. and more \n\n\n"))
        assertConsistent("typed blank line")
    }

    func testNormalizingInsertedText() {
        XCTAssertEqual(normalizingInsertedText("a\r\n\r\nb"), "a\nb")
        XCTAssertEqual(normalizingInsertedText("\n\na  \n \t\nb\n\n"), "\na\nb\n")
        XCTAssertEqual(normalizingInsertedText("a\n\nb"), "a\nb")
        XCTAssertEqual(normalizingInsertedText("> a\n>\n> b"), "> a\n> b")
        XCTAssertEqual(normalizingInsertedText("one line  "), "one line  ")
        XCTAssertEqual(normalizingInsertedText("line\n\n"), "line\n\n") // one line: only endings change
        XCTAssertEqual(normalizingInsertedText("\n"), "\n")
        XCTAssertEqual(normalizingInsertedText("\r"), "\n")
    }

    func testNormalizingLineEndings() {
        XCTAssertEqual(normalizingLineEndings("a\r\nb\rc\nd\u{2028}e\u{2029}f\r\r\n"), "a\nb\nc\nd\ne\nf\n\n")
        XCTAssertEqual(normalizingLineEndings("🌊\r\n"), "🌊\n")
    }

    // MARK: - Changes from outside

    /// Applies edits the way the app does when another window changes the document.
    private func external(_ edits: [TextEdit]) {
        for e in edits { backing.text.replaceCharacters(in: e.range, with: e.replacement) }
        let reports = backing.reports
        editor.apply(edits)
        XCTAssertEqual(backing.reports, reports, "external edits must not be echoed back")
    }

    func testExternalEditsKeepTheSelectionInPlace() {
        open("One *two* three.\n\nFour **five** six.\n")
        let five = (tv.string as NSString).range(of: "five")
        tv.setSelectedRange(five)
        external([
            TextEdit(range: NSRange(location: 0, length: 3), replacement: "🌊 Uno"), // before: shifts
            TextEdit(range: NSRange(location: 22, length: 0), replacement: " and more"), // after "Four" … still before
        ])
        XCTAssertEqual((tv.string as NSString).substring(with: tv.selectedRange()), "five")
        assertConsistent("edits before the selection")

        let sel = tv.selectedRange()
        external([TextEdit(range: NSRange(location: NSMaxRange(sel) + 2, length: 3), replacement: "")])
        XCTAssertEqual(tv.selectedRange(), sel)
        assertConsistent("edit after the selection")

        external([TextEdit(range: NSRange(location: sel.location - 1, length: 3), replacement: "*X")])
        XCTAssertEqual(tv.selectedRange(), NSRange(location: sel.location - 1, length: sel.length))
        assertConsistent("edit overlapping the selection")
        XCTAssertFalse(tv.undoManager!.canUndo)
    }

    func testTypingAfterExternalEditsStaysInStep() {
        open("Alpha.\n\nBeta.\n")
        caret(after: "Beta")
        external([TextEdit(range: NSRange(location: 0, length: 0), replacement: "# Title\n\n")])
        type(" *gamma*")
        XCTAssertEqual(tv.string, "# Title\n\nAlpha.\n\nBeta *gamma*.\n")
        assertConsistent("typed after external edit")
    }
}
