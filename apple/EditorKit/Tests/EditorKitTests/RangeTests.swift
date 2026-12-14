import AppKit
import XCTest
@testable import EditorKit

/// The range arithmetic behind incremental restyling and external edits.
@MainActor
final class RangeTests: XCTestCase {
    private func r(_ loc: Int, _ len: Int) -> NSRange { NSRange(location: loc, length: len) }

    /// `edited` and `delta` as NSTextStorage reports a replacement of `old` with `new` characters.
    private func adjust(_ range: NSRange, replacing old: NSRange, with new: Int, length: Int) -> NSRange {
        EditorController.adjust(range, edited: r(old.location, new), delta: new - old.length, length: length)
    }

    func testAdjustMovesRangesAfterTheEdit() {
        // Text of 20; insert 3 at 5: a range at 10..<14 moves to 13..<17.
        XCTAssertEqual(adjust(r(10, 4), replacing: r(5, 0), with: 3, length: 23), r(13, 4))
        // Delete 5..<8: it moves back.
        XCTAssertEqual(adjust(r(10, 4), replacing: r(5, 3), with: 0, length: 17), r(7, 4))
    }

    func testAdjustLeavesRangesBeforeTheEdit() {
        XCTAssertEqual(adjust(r(0, 4), replacing: r(5, 2), with: 6, length: 24), r(0, 4))
    }

    func testAdjustGrowsRangesTheEditTouches() {
        // Typing at the end of a range extends it, so its paragraph is restyled.
        XCTAssertEqual(adjust(r(0, 5), replacing: r(5, 0), with: 2, length: 22), r(0, 7))
        // Typing at its start too.
        XCTAssertEqual(adjust(r(5, 5), replacing: r(5, 0), with: 2, length: 22), r(5, 7))
        // An edit inside it grows or shrinks it.
        XCTAssertEqual(adjust(r(2, 10), replacing: r(4, 4), with: 1, length: 17), r(2, 7))
        // An edit that swallows it leaves the replacement's range.
        XCTAssertEqual(adjust(r(6, 2), replacing: r(4, 8), with: 3, length: 15), r(4, 3))
        // An edit straddling its start.
        XCTAssertEqual(adjust(r(6, 6), replacing: r(4, 4), with: 0, length: 16), r(4, 4))
    }

    func testAdjustClampsToTheText() {
        XCTAssertEqual(adjust(r(18, 2), replacing: r(0, 10), with: 0, length: 10), r(8, 2))
        XCTAssertEqual(EditorController.adjust(r(18, 5), edited: r(0, 0), delta: -10, length: 10), r(8, 2))
    }

    private func transform(_ sel: NSRange, _ loc: Int, _ len: Int, _ s: String) -> NSRange {
        EditorController.transform(sel, by: TextEdit(range: r(loc, len), replacement: s))
    }

    func testTransformKeepsTheSelectionWithItsText() {
        XCTAssertEqual(transform(r(10, 3), 2, 0, "abc"), r(13, 3)) // insert before
        XCTAssertEqual(transform(r(10, 3), 2, 4, ""), r(6, 3)) // delete before
        XCTAssertEqual(transform(r(10, 3), 20, 2, "x"), r(10, 3)) // after
        XCTAssertEqual(transform(r(10, 0), 10, 0, "abc"), r(10, 0)) // insert at the caret: caret stays
        XCTAssertEqual(transform(r(10, 3), 13, 0, "abc"), r(10, 3)) // insert at the selection's end
        XCTAssertEqual(transform(r(10, 3), 11, 1, "🌊"), r(10, 4)) // replace inside: grows
        XCTAssertEqual(transform(r(10, 3), 8, 4, "xy"), r(8, 3)) // overlaps its start
        XCTAssertEqual(transform(r(10, 0), 8, 4, "xy"), r(8, 0)) // caret inside deleted text
        XCTAssertEqual(transform(r(10, 3), 9, 10, ""), r(9, 0)) // swallowed
    }
}
