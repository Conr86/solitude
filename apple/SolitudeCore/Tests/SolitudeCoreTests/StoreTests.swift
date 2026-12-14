import Foundation
import Testing
import SolitudeCore

/// A fresh store file in a temporary folder, removed when the test ends.
private func withStorePath(_ body: (String) async throws -> Void) async throws {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("solitude-tests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try await body(dir.appendingPathComponent("solitude.db").path)
}

@Test func textSurvivesReopeningTheStore() async throws {
    try await withStorePath { path in
        var store: Store? = try await Store.open(path: path)
        let ws = try await store!.createWorkspace(name: "Novel")
        var doc: Document? = try await store!.createDocument(workspaceId: ws.id)
        let id = doc!.id()
        try doc!.splice(start: 0, deleteLen: 0, insert: "# One\nIt was 👩‍👩‍👧 night.")
        // NSString lengths and ranges are what the editor sends.
        let text = "# One\nIt was 👩‍👩‍👧 night." as NSString
        #expect(doc!.lenUtf16() == UInt64(text.length))
        let range = text.range(of: "night")
        try doc!.splice(start: UInt64(range.location), deleteLen: UInt64(range.length), insert: "day")
        try await store!.flush()
        doc = nil
        store = nil

        let reopened = try await Store.open(path: path)
        #expect(try await reopened.workspaces().map(\.name) == ["Novel"])
        let back = try await reopened.openDocument(id: id)
        #expect(back.text() == "# One\nIt was 👩‍👩‍👧 day.")
    }
}

@Test func errorsCrossTheBridgeAsThrows() async throws {
    try await withStorePath { path in
        let store = try await Store.open(path: path)
        let ws = try await store.createWorkspace(name: "Novel")
        let doc = try await store.createDocument(workspaceId: ws.id)
        #expect(throws: CoreError.self) { try doc.splice(start: 1, deleteLen: 0, insert: "x") }
        await #expect(throws: CoreError.self) { try await store.openDocument(id: "not-a-uuid") }
    }
}
