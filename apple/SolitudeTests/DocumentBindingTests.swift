import AppKit
import EditorKit
import SolitudeCore
import XCTest

/// The editor wired to real Loro-backed documents through the core.
@MainActor
final class DocumentBindingTests: XCTestCase {
    private var dir: URL!
    private var store: Store!
    private var windows: [NSWindow] = []

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("solitude-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        store = try await Store.open(path: dir.appendingPathComponent("solitude.db").path)
    }

    override func tearDown() async throws {
        windows = []
        store = nil
        try? FileManager.default.removeItem(at: dir)
    }

    /// An editor on `document` in its own window, as the app shows it.
    private func show(_ document: Document) -> DocumentBinding {
        let binding = DocumentBinding(document: document)
        let tv = binding.editor.textView
        tv.isRichText = false
        tv.allowsUndo = true
        tv.isAutomaticQuoteSubstitutionEnabled = false
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = tv
        tv.frame = window.contentLayoutRect
        window.makeFirstResponder(tv)
        windows.append(window)
        return binding
    }

    private func type(_ s: String, into binding: DocumentBinding) {
        let tv = binding.editor.textView
        for ch in s { tv.insertText(String(ch), replacementRange: tv.selectedRange()) }
    }

    func testTypingReachesTheDocumentAndSurvivesReopening() async throws {
        let ws = try await store.createWorkspace(name: "Novel")
        var doc: Document? = try await store.createDocument(workspaceId: ws.id)
        let id = doc!.id()
        var editor: DocumentBinding? = show(doc!)
        type("# One\n🌊 It was *dark*.", into: editor!)
        editor!.editor.textView.deleteBackward(nil)
        type("!", into: editor!)
        XCTAssertEqual(doc!.text(), "# One\n🌊 It was *dark*!")
        XCTAssertEqual(doc!.text(), editor!.editor.textView.string)

        try await store.flush()
        editor = nil
        doc = nil
        let reopened = try await store.openDocument(id: id)
        XCTAssertEqual(reopened.text(), "# One\n🌊 It was *dark*!")
    }

    func testTwoEditorsOnOneDocumentStayInStep() async throws {
        let ws = try await store.createWorkspace(name: "Novel")
        let docA = try await store.createDocument(workspaceId: ws.id)
        try docA.splice(start: 0, deleteLen: 0, insert: "First 🌊 paragraph.\nSecond **bold** paragraph.\n")
        let docB = try await store.openDocument(id: docA.id())
        let a = show(docA), b = show(docB)

        // B's caret sits on "bold"; A types before it and pastes after it.
        let tvB = b.editor.textView
        let bold = (tvB.string as NSString).range(of: "bold")
        tvB.setSelectedRange(bold)
        a.editor.textView.setSelectedRange(NSRange(location: 0, length: 0))
        type("Note: ", into: a)
        a.editor.textView.setSelectedRange(NSRange(location: (a.editor.textView.string as NSString).length, length: 0))
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString("Third,\r\npasted from Windows.", forType: .string)
        a.editor.textView.paste(nil)

        let expected = "Note: First 🌊 paragraph.\nSecond **bold** paragraph.\nThird,\npasted from Windows."
        XCTAssertEqual(docA.text(), expected)
        XCTAssertEqual(a.editor.textView.string, expected)
        XCTAssertEqual(tvB.string, expected)
        XCTAssertEqual((tvB.string as NSString).substring(with: tvB.selectedRange()), "bold")

        // And back the other way, through a deletion across the emoji.
        let wave = (tvB.string as NSString).range(of: "🌊 ")
        tvB.setSelectedRange(wave)
        tvB.deleteBackward(nil)
        XCTAssertEqual(a.editor.textView.string, docA.text())
        XCTAssertFalse(a.editor.textView.string.contains("🌊"))
    }
}
