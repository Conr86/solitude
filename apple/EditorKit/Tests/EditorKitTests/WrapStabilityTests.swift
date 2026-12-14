import AppKit
import XCTest
@testable import EditorKit

@MainActor
final class WrapStabilityTests: XCTestCase {
    /// Revealing a paragraph's markers must not change where its lines break.
    /// Only guaranteed when the right margin has room for the markers; in a very
    /// narrow window (margin ~40pt) a marker-heavy line can still wrap.
    func testRevealDoesNotRewrap() {
        for width in stride(from: 900.0, through: 1600.0, by: 37.0) {
            assertStable(width: width)
        }
    }

    private func assertStable(width: CGFloat, file: StaticString = #filePath, line: UInt = #line) {
        let editor = EditorController(text: sampleText)
        let tv = editor.textView
        tv.isVerticallyResizable = true
        // setFrameSize, as a window's resizing calls it: assigning `frame` doesn't
        // reach EditorTextView's override, which would leave the narrowest column.
        tv.setFrameSize(NSSize(width: width, height: 4000))
        XCTAssertEqual((tv.textContainer as! ColumnTextContainer).columnWidth, min(tv.measure, width - 96),
                       file: file, line: line)
        let lm = tv.layoutManager!
        let text = tv.textStorage!.string as NSString

        func lineStarts(_ para: NSRange) -> [Int] {
            lm.ensureLayout(for: tv.textContainer!)
            let glyphs = lm.glyphRange(forCharacterRange: para, actualCharacterRange: nil)
            var starts: [Int] = []
            lm.enumerateLineFragments(forGlyphRange: glyphs) { _, _, _, range, _ in
                starts.append(lm.characterIndexForGlyph(at: range.location))
            }
            return starts
        }

        var paragraphs: [NSRange] = []
        text.enumerateSubstrings(in: NSRange(location: 0, length: text.length), options: .byParagraphs) { _, _, enclosing, _ in
            paragraphs.append(enclosing)
        }

        // Park the caret on the last paragraph so every other one is hidden.
        tv.setSelectedRange(NSRange(location: text.length, length: 0))
        let hidden = paragraphs.map(lineStarts)

        var multiLineWithMarkers = 0
        for (i, para) in paragraphs.enumerated().dropLast() where para.length > 1 {
            tv.setSelectedRange(NSRange(location: para.location, length: 0))
            let revealed = lineStarts(para)
            XCTAssertEqual(revealed, hidden[i],
                           "width \(width): rewrapped: \(text.substring(with: para).prefix(40))",
                           file: file, line: line)
            if revealed.count > 1, !MarkdownScanner.scan(text, paragraph: para).isEmpty {
                multiLineWithMarkers += 1
            }
        }
        XCTAssertGreaterThan(multiLineWithMarkers, 2, "test would be vacuous", file: file, line: line)
    }
}
