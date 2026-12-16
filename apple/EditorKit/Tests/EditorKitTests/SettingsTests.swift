import AppKit
import XCTest
@testable import EditorKit

/// Changing the settings under an open editor, and typewriter scrolling, in a
/// scroll view like the app's.
@MainActor
final class SettingsTests: XCTestCase {
    private var window: NSWindow!
    private var scroll: NSScrollView!
    private var editor: EditorController!
    private var tv: EditorTextView { editor.textView }

    private let chapter = (1...80).map { "Paragraph \($0) of a *long* chapter about the tide." }.joined(separator: "\n")

    private func open(_ text: String, _ settings: EditorSettings = EditorSettings()) {
        editor = EditorController(text: text, settings: settings)
        tv.isRichText = false
        tv.allowsUndo = true
        tv.isVerticallyResizable = true
        tv.autoresizingMask = [.width]
        tv.minSize = .zero
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 800),
                          styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.documentView = tv
        window.contentView = scroll
        window.layoutIfNeeded()
        window.makeFirstResponder(tv)
    }

    override func tearDown() async throws {
        window = nil
        scroll = nil
        editor = nil
    }

    /// How far the caret's line is from halfway down the visible area.
    private var offCentre: CGFloat {
        let lm = tv.layoutManager!, caret = tv.selectedRange().location
        lm.ensureLayout(for: tv.textContainer!)
        let atEmptyLine = caret == (tv.string as NSString).length && lm.extraLineFragmentTextContainer != nil
        let line = atEmptyLine ? lm.extraLineFragmentUsedRect
            : lm.boundingRect(forGlyphRange: NSRange(location: lm.glyphIndexForCharacter(at: max(0, caret - 1)), length: 1),
                              in: tv.textContainer!)
        let clip = scroll.contentView
        let inClip = tv.convert(NSPoint(x: 0, y: line.midY + tv.textContainerOrigin.y), to: clip)
        return abs(inClip.y - clip.bounds.midY)
    }

    private func type(_ s: String) {
        for ch in s { tv.insertText(String(ch), replacementRange: tv.selectedRange()) }
    }

    func testTypewriterKeepsTheCaretLineHalfwayDown() {
        open(chapter, EditorSettings(typewriter: true))
        let end = (tv.string as NSString).length
        // The first line, the middle and the last line can all be centred.
        for location in [0, end / 2, end] {
            tv.setSelectedRange(NSRange(location: location, length: 0))
            type("a")
            XCTAssertLessThan(offCentre, 20, "typing at \(location)")
        }
        tv.moveToEndOfDocument(nil)
        type("\nOne\nTwo\n")
        XCTAssertLessThan(offCentre, 20, "an empty last line")
        tv.deleteBackward(nil)
        XCTAssertLessThan(offCentre, 20, "deleting")
        for _ in 0..<12 { tv.moveUp(nil) }
        XCTAssertLessThan(offCentre, 20, "moving up")
        tv.moveToBeginningOfDocument(nil)
        XCTAssertLessThan(offCentre, 20, "jumping to the start")
    }

    func testTypewriterInAnEmptyDocument() {
        open("", EditorSettings(typewriter: true))
        type("Once")
        XCTAssertLessThan(offCentre, 20)
    }

    func testTypewriterStaysCentredWhenTheWindowChangesHeight() {
        open(chapter, EditorSettings(typewriter: true))
        tv.moveToEndOfDocument(nil)
        for height in [500.0, 1000.0] {
            window.setContentSize(NSSize(width: 1100, height: height))
            window.layoutIfNeeded()
            XCTAssertLessThan(offCentre, 20, "at \(height)")
        }
    }

    func testPlacingTheCaretDoesNotScroll() {
        open(chapter, EditorSettings(typewriter: true))
        tv.moveToBeginningOfDocument(nil)
        let before = scroll.contentView.bounds.origin
        tv.setSelectedRange(NSRange(location: 300, length: 0)) // what a click does
        XCTAssertEqual(scroll.contentView.bounds.origin, before)
    }

    func testTurningTypewriterOnAndOff() {
        open(chapter)
        tv.moveToEndOfDocument(nil)
        XCTAssertGreaterThan(offCentre, 100)
        editor.settings.typewriter = true
        XCTAssertLessThan(offCentre, 20)
        editor.settings.typewriter = false
        XCTAssertEqual(tv.textContainerInset.height, 64)
        XCTAssertTrue(tv.visibleRect.contains(NSPoint(x: tv.bounds.midX, y: tv.bounds.maxY - 80)))
    }

    func testChangingTypographyRestylesLikeAFreshEditor() {
        open("# One\nSome *emphasis* and “speech”.\n> A quote\n***\nThe end.")
        tv.setSelectedRange(NSRange(location: 10, length: 0))
        let settings = EditorSettings(textSize: 23, lineHeight: 1.4, columnWidth: 500)
        editor.settings = settings
        let fresh = EditorController(text: tv.string, settings: settings)
        fresh.textView.setSelectedRange(tv.selectedRange())
        XCTAssertEqual(tv.textStorage, fresh.textView.textStorage)
        XCTAssertEqual((tv.textContainer as? ColumnTextContainer)?.columnWidth, 500)
        type("x")
        let font = tv.textStorage?.attribute(.font, at: 10, effectiveRange: nil) as? NSFont
        XCTAssertEqual(font?.pointSize, 23)
    }
}
