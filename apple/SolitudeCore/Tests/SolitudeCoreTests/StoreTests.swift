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

@Test func wordCountsCrossTheBridge() async throws {
    try await withStorePath { path in
        let store = try await Store.open(path: path)
        let ws = try await store.createWorkspace(name: "Novel")
        let doc = try await store.createDocument(workspaceId: ws.id)
        try doc.splice(start: 0, deleteLen: 0, insert: "# One\n***\ncafé 👩‍👩‍👧 *naïve*")
        #expect(doc.wordCount() == 3)
        #expect(try await store.wordCounts(ids: [doc.id()]) == [doc.id(): 3])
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

@Test func treeChangesCrossTheBridge() async throws {
    try await withStorePath { path in
        let store = try await Store.open(path: path)
        let ws = try await store.createWorkspace(name: "Writing")
        let tree = try await store.openWorkspace(workspaceId: ws.id)
        let project = try await tree.create(kind: .project, title: "The Lighthouse", parent: nil, index: .max)
        let world = try await tree.create(kind: .world, title: "The Drowned Coast", parent: nil, index: .max)
        _ = try await tree.create(kind: .document, title: "Landfall", parent: project, index: .max)
        try tree.setWorld(project: project, world: world)

        let nodes = tree.nodes()
        #expect(nodes.map(\.title) == ["The Lighthouse", "Landfall", "The Drowned Coast"])
        #expect(nodes[0].world == world)
        #expect(nodes[1].manuscript)
        #expect(!tree.canCreate(kind: .project, parent: world))
        #expect(throws: CoreError.self) {
            try tree.moveNode(id: project, parent: world, index: 0)
        }
        // A document's content doc opens like any other.
        let doc = try await store.openDocument(id: try #require(nodes[1].docId))
        try doc.splice(start: 0, deleteLen: 0, insert: "The tide came in.")
        #expect(doc.text() == "The tide came in.")
    }
}

@Test func aVaultImportsAcrossTheBridge() async throws {
    try await withStorePath { path in
        let vault = URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent("Vault")
        let files = [
            "Stories/Tide/Index.md": "---\nlongform:\n  format: scenes\n  title: Tide\n  scenes:\n    - Landfall\n---\n",
            "Stories/Tide/Landfall.md": "The boat came in.\n\nWe walked up.",
            "Outlines/Tide.md": "A keeper.",
        ]
        for (name, text) in files {
            let url = vault.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
        let scan = try await scanVault(path: vault.path)
        #expect(scan.projects.map(\.title) == ["Tide"])

        let store = try await Store.open(path: path)
        let ws = try await store.createWorkspace(name: "Writing")
        let tree = try await store.openWorkspace(workspaceId: ws.id)
        let summary = try await tree.importVault(plan: ImportPlan(
            path: vault.path, worlds: [], outlines: "Outlines",
            outlineProjects: [OutlineChoice(outline: "Tide", project: scan.projects[0].path)]))
        #expect(summary.documents == 2 && summary.warnings.isEmpty)
        #expect(tree.nodes().map(\.title) == ["Stories", "Tide", "Outline", "Landfall"])
        let landfall = try #require(tree.nodes().last?.docId)
        #expect(try await store.openDocument(id: landfall).text() == "The boat came in.\nWe walked up.")
    }
}

@Test func exportsCrossTheBridge() async throws {
    try await withStorePath { path in
        let out = URL(fileURLWithPath: path).deletingLastPathComponent()
        let store = try await Store.open(path: path)
        let ws = try await store.createWorkspace(name: "Writing")
        let tree = try await store.openWorkspace(workspaceId: ws.id)
        let project = try await tree.create(kind: .project, title: "Tide", parent: nil, index: .max)
        _ = try await tree.create(kind: .document, title: "Landfall", parent: project, index: .max)
        let doc = try await store.openDocument(id: try #require(tree.nodes().last?.docId))
        try doc.splice(start: 0, deleteLen: 0, insert: "The boat came in.\nWe walked up.")

        let files = try await tree.exportFiles(id: project, into: out.path)
        #expect(files.documents == 1 && files.warnings.isEmpty)
        #expect(FileManager.default.fileExists(atPath: files.path + "/Landfall.md"))

        let book = out.appendingPathComponent("Tide.md")
        _ = try await tree.exportManuscript(project: project, path: book.path, titles: true)
        #expect(try String(contentsOf: book, encoding: .utf8) == "# Landfall\n\nThe boat came in.\n\nWe walked up.\n")
    }
}
