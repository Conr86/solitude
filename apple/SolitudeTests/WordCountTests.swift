import SolitudeCore
import XCTest

/// What the sidebar and the chapter buttons are worked out from.
final class WordCountTests: XCTestCase {
    private func node(_ id: String, in parent: String? = nil, _ kind: NodeKind = .document,
                      flag: Bool = false, manuscript: Bool = false, world: String? = nil) -> Node {
        Node(id: id, parent: parent, kind: kind, title: id, docId: kind == .document ? "doc-\(id)" : nil,
             inManuscript: flag, manuscript: manuscript, world: world)
    }

    /// A novel with a part, an outline and a research folder, next to some notes.
    private var outline: Outline {
        Outline(nodes: [
            node("stories", .folder),
            node("novel", in: "stories", .project, world: "coast"),
            node("outline", in: "novel"),
            node("prologue", in: "novel", flag: true, manuscript: true),
            node("part", in: "novel", .folder, flag: true),
            node("feast", in: "part", flag: true, manuscript: true),
            node("cut", in: "part"),
            node("research", in: "novel", .folder),
            node("tides", in: "research", flag: true),
            node("epilogue", in: "novel", flag: true, manuscript: true),
            node("other", in: "stories", .project),
            node("start", in: "other", flag: true, manuscript: true),
            node("idea"),
            node("coast", .world),
            node("places", in: "coast", .folder),
            node("harbour", in: "places"),
        ])
    }

    func testProjectsCountTheirManuscript() {
        let words = ["doc-outline": 1, "doc-prologue": 10, "doc-feast": 100, "doc-cut": 1000,
                     "doc-tides": 10_000, "doc-epilogue": 100_000, "doc-start": 5, "doc-idea": 7]
        XCTAssertEqual(outline.manuscriptWords(of: "novel", words), 100_110)
        XCTAssertEqual(outline.manuscriptWords(of: "other", words), 5)
        XCTAssertEqual(outline.manuscriptWords(of: "novel", [:]), 0)
    }

    func testAnOpenProjectShowsItselfAndItsWorld() {
        for id in ["outline", "feast", "tides", "places", "harbour"] {
            XCTAssertTrue(outline.project("novel", shows: id), id)
        }
        for id in ["novel", "coast", "stories", "idea", "other", "start", "missing"] {
            XCTAssertFalse(outline.project("novel", shows: id), id)
        }
        XCTAssertFalse(outline.project("other", shows: "harbour")) // no world
        XCTAssertEqual(outline.firstDocument(in: "novel")?.id, "prologue") // not the outline
        XCTAssertNil(outline.firstDocument(in: "coast"))
    }

    func testDropsLandBeforeTheRowBelow() {
        // In the tree, the novel holds: outline, prologue, part, research, epilogue.
        func at(_ id: String, _ next: String?) -> UInt64 { outline.index(moving: id, to: "novel", before: next) }
        XCTAssertEqual(at("prologue", "epilogue"), 3) // down, past research, which is in another section
        XCTAssertEqual(at("epilogue", "prologue"), 1) // up
        XCTAssertEqual(at("part", "part"), 2) // where it was
        XCTAssertEqual(at("idea", "part"), 2) // from outside
        XCTAssertEqual(at("prologue", nil), .max)
    }

    func testChaptersFollowManuscriptOrder() {
        func around(_ id: String) -> [String?] {
            let (previous, next) = outline.chapters(around: id)
            return [previous?.id, next?.id]
        }
        XCTAssertEqual(around("prologue"), [nil, "feast"])
        XCTAssertEqual(around("feast"), ["prologue", "epilogue"]) // in and out of a part
        XCTAssertEqual(around("epilogue"), ["feast", nil]) // not the next project's
        for outside in ["outline", "cut", "tides", "idea", "start", "novel"] {
            XCTAssertEqual(around(outside), [nil, nil], outside)
        }
    }

    func testTheSessionCountsWordsAddedSinceItStarted() {
        var counts = WordCounts()
        counts.found(["a": 1000, "b": 50])
        XCTAssertEqual(counts.session, 0)
        counts.changed("a", 1200)
        counts.found("a", 1200) // reopening it isn't a fresh start
        XCTAssertEqual(counts.session, 200)
        counts.changed("b", 20)
        XCTAssertEqual(counts.session, 170)
        counts.found("new", 0)
        counts.changed("new", 30)
        XCTAssertEqual(counts.session, 200)
        counts.found(["imported": 90_000]) // written elsewhere
        XCTAssertEqual(counts.session, 200)
        counts.startSession()
        XCTAssertEqual(counts.session, 0)
        counts.changed("a", 100)
        XCTAssertEqual(counts.session, 0)
    }
}
