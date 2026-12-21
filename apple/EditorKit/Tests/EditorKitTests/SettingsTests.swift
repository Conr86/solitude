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

    private func color(at i: Int) -> NSColor? {
        tv.textStorage?.attribute(.foregroundColor, at: i, effectiveRange: nil) as? NSColor
    }

    /// The areas of the editor that `body` asks to have redrawn. (`needsDisplay`
    /// can read false just after it's set, so it can't be checked directly.)
    private func redraws(during body: () -> Void) -> [NSRect] {
        typealias Function = @convention(c) (AnyObject, Selector, NSRect) -> Void
        let selector = #selector(NSView.setNeedsDisplay(_:) as (NSView) -> (NSRect) -> Void)
        // Whichever class implements it; put back afterwards.
        let method = class_getInstanceMethod(EditorTextView.self, selector)!
        let original = method_getImplementation(method)
        let call = unsafeBitCast(original, to: Function.self)
        let view = tv
        var rects: [NSRect] = []
        let record: @convention(block) (AnyObject, NSRect) -> Void = { object, rect in
            if object === view { rects.append(rect) }
            call(object, selector, rect)
        }
        method_setImplementation(method, imp_implementationWithBlock(record))
        defer { method_setImplementation(method, original) }
        body()
        return rects
    }

    func testMovingTheFocusRedrawsTheTextStraightAway() {
        open(chapter)
        let third = (tv.string as NSString).range(of: "Paragraph 3")
        tv.setSelectedRange(NSRange(location: 0, length: 0))
        let lm = tv.layoutManager!, container = tv.textContainer!
        lm.ensureLayout(for: container)
        let both = lm.boundingRect(forGlyphRange: NSRange(location: 0, length: NSMaxRange(third)), in: container)
            .offsetBy(dx: tv.textContainerOrigin.x, dy: tv.textContainerOrigin.y)
        // Asked for by the move itself, not by the layout that comes later.
        let rects = redraws { tv.setSelectedRange(NSRange(location: third.location, length: 0)) }
        XCTAssertTrue(rects.contains { $0.contains(both) }, "\(rects)")
        XCTAssertEqual(color(at: 0), EditorColors.body)
        XCTAssertEqual(color(at: third.location), EditorColors.focused)
    }

    func testTurningTheFocusedParagraphOffAndOn() {
        open("First one.\nSecond one.\n> A quote")
        tv.setSelectedRange(NSRange(location: 0, length: 0))
        XCTAssertEqual(color(at: 12), EditorColors.body)
        editor.settings.focusParagraph = false
        XCTAssertFalse(tv.showsFocusRule)
        for location in [0, 12, 25] {
            tv.setSelectedRange(NSRange(location: location, length: 0))
            XCTAssertEqual(color(at: 0), EditorColors.focused)
            XCTAssertEqual(color(at: 12), EditorColors.focused)
            XCTAssertEqual(color(at: 27), .secondaryLabelColor)
        }
        // Markers still show only where the cursor is.
        XCTAssertNil(tv.textStorage?.attribute(.solitudeHidden, at: 23, effectiveRange: nil))
        tv.setSelectedRange(NSRange(location: 0, length: 0))
        XCTAssertNotNil(tv.textStorage?.attribute(.solitudeHidden, at: 23, effectiveRange: nil))
        editor.settings.focusParagraph = true
        XCTAssertTrue(tv.showsFocusRule)
        XCTAssertEqual(color(at: 0), EditorColors.focused)
        XCTAssertEqual(color(at: 12), EditorColors.body)
    }

    func testTurningDialogueOffAndChangingItsColour() {
        open("He said “hello” to her.")
        let kern = { self.tv.textStorage?.attribute(.kern, at: 10, effectiveRange: nil) as? CGFloat }
        XCTAssertEqual(color(at: 10), EditorColors.dialogue(.blue))
        XCTAssertNotNil(kern())
        editor.settings.dialogue = nil
        XCTAssertEqual(color(at: 10), color(at: 0))
        XCTAssertNil(kern())
        editor.settings.dialogue = .rose
        XCTAssertEqual(color(at: 10), EditorColors.dialogue(.rose))
        XCTAssertNotNil(kern())
        let fresh = EditorController(text: tv.string, settings: editor.settings)
        fresh.textView.setSelectedRange(tv.selectedRange())
        XCTAssertEqual(tv.textStorage, fresh.textView.textStorage)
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
