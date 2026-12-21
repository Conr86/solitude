import SolitudeCore
import XCTest

/// Putting a backup in place of the store at launch.
final class PendingRestoreTests: XCTestCase {
    private var dir: URL!
    private var storeURL: URL { dir.appendingPathComponent("solitude.db") }

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("solitude-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
    }

    /// Writes `text` into a new store's only document and backs it up to `backup`.
    /// Returns the document's ID.
    private func makeStore(_ text: String, backup: URL) async throws -> String {
        let store = try await Store.open(path: storeURL.path)
        let ws = try await store.createWorkspace(name: "Novel")
        let doc = try await store.createDocument(workspaceId: ws.id)
        try doc.splice(start: 0, deleteLen: 0, insert: text)
        try await store.flush()
        try await store.backUp(path: backup.path)
        return doc.id()
    }

    private func change(_ id: String, to text: String) async throws {
        let store = try await Store.open(path: storeURL.path)
        let doc = try await store.openDocument(id: id)
        try doc.splice(start: 0, deleteLen: UInt64(doc.text().utf16.count), insert: text)
        try await store.flush()
    }

    private func assertText(of id: String, _ expected: String, line: UInt = #line) async throws {
        let text = try await Store.open(path: storeURL.path).openDocument(id: id).text()
        XCTAssertEqual(text, expected, line: line)
    }

    func testNothingHappensUnlessAsked() throws {
        XCTAssertNil(try PendingRestore.apply(store: storeURL))
    }

    func testTheBackupReplacesTheStore() async throws {
        let backup = dir.appendingPathComponent("backup.db")
        let id = try await makeStore("It was dark.", backup: backup)
        try await change(id, to: "It was light.")
        try await assertText(of: id, "It was light.")

        let request = PendingRestore.Request(backup: backup.path, before: "/somewhere")
        try PendingRestore.request(request, store: storeURL)
        XCTAssertEqual(try PendingRestore.apply(store: storeURL), request)
        try await assertText(of: id, "It was dark.")
        // Asked once, done once.
        XCTAssertNil(try PendingRestore.apply(store: storeURL))
        XCTAssertFalse(FileManager.default.fileExists(atPath: storeURL.path + ".restoring"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: backup.path))
    }

    func testSomethingElseLeavesTheStoreAlone() async throws {
        let backup = dir.appendingPathComponent("backup.db")
        let id = try await makeStore("It was dark.", backup: backup)
        let notes = dir.appendingPathComponent("notes.txt")
        try Data("not a database".utf8).write(to: notes)

        try PendingRestore.request(.init(backup: notes.path), store: storeURL)
        XCTAssertThrowsError(try PendingRestore.apply(store: storeURL))
        try await assertText(of: id, "It was dark.")

        try PendingRestore.request(.init(backup: dir.appendingPathComponent("gone.db").path), store: storeURL)
        XCTAssertThrowsError(try PendingRestore.apply(store: storeURL))
        try await assertText(of: id, "It was dark.")
        // A failed restore isn't tried again at the next launch.
        XCTAssertNil(try PendingRestore.apply(store: storeURL))
    }
}
