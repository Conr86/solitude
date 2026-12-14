import XCTest
@testable import EditorKit

final class MarkdownScannerTests: XCTestCase {
    private func scan(_ s: String) -> [MarkdownSpan] {
        let ns = s as NSString
        return MarkdownScanner.scan(ns, paragraph: NSRange(location: 0, length: ns.length))
    }

    private func r(_ loc: Int, _ len: Int) -> NSRange { NSRange(location: loc, length: len) }

    func testHeading() {
        XCTAssertEqual(scan("## Title\n"), [MarkdownSpan(kind: .heading(2), content: r(3, 5), markers: [r(0, 3)])])
        XCTAssertEqual(scan("#hashtag"), [])
        XCTAssertEqual(scan("#######  too deep"), [])
    }

    func testBlockquote() {
        XCTAssertEqual(scan("> quoted"), [MarkdownSpan(kind: .blockquote, content: r(2, 6), markers: [r(0, 2)])])
    }

    func testSceneBreak() {
        XCTAssertEqual(scan("***").map(\.kind), [.sceneBreak])
        XCTAssertEqual(scan("* * *\n").map(\.kind), [.sceneBreak])
        XCTAssertEqual(scan("**").map(\.kind), [])
    }

    func testEmphasis() {
        XCTAssertEqual(scan("a *b* c"), [MarkdownSpan(kind: .italic, content: r(3, 1), markers: [r(2, 1), r(4, 1)])])
        XCTAssertEqual(scan("**bold**"), [MarkdownSpan(kind: .bold, content: r(2, 4), markers: [r(0, 2), r(6, 2)])])
        XCTAssertEqual(scan("***both***"), [MarkdownSpan(kind: .boldItalic, content: r(3, 4), markers: [r(0, 3), r(7, 3)])])
    }

    func testNested() {
        XCTAssertEqual(scan("**a *b* c**").map(\.kind), [.bold, .italic])
        XCTAssertEqual(scan("*a **b** c*").map(\.kind), [.italic, .bold])
    }

    func testNotEmphasis() {
        XCTAssertEqual(scan("snake_case_word"), [])
        XCTAssertEqual(scan("a * b * c"), [])
        XCTAssertEqual(scan("*unclosed"), [])
    }

    func testUTF16Offsets() {
        // 🌊 is two UTF-16 code units.
        XCTAssertEqual(scan("🌊 *x*"), [MarkdownSpan(kind: .italic, content: r(4, 1), markers: [r(3, 1), r(5, 1)])])
    }

    func testHeadingWithInline() {
        XCTAssertEqual(scan("# A *b*").map(\.kind), [.heading(1), .italic])
    }
}
