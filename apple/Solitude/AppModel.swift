import Foundation
import Observation
import SolitudeCore

/// Opens the store and the document being written. Until Milestone 4 adds
/// the project tree, that is the first document of the first workspace.
@MainActor @Observable
final class AppModel {
    enum State {
        case loading
        case ready(Document)
        case failed(String)
    }

    private(set) var state = State.loading
    private(set) var store: Store?

    func load() async {
        guard case .loading = state else { return }
        do {
            let store = try await Store.open(path: try Self.storePath())
            self.store = store
            let workspace = if let first = try await store.workspaces().first {
                first
            } else {
                try await store.createWorkspace(name: "Writing")
            }
            let document = if let id = try await store.documents(workspaceId: workspace.id).first {
                try await store.openDocument(id: id)
            } else {
                try await store.createDocument(workspaceId: workspace.id)
            }
            state = .ready(document)
        } catch {
            state = .failed("\(error)")
        }
    }

    /// Writes every unsaved edit. Called before quitting.
    func flush() async {
        do {
            try await store?.flush()
        } catch {
            NSLog("Solitude: couldn't save before quitting: %@", "\(error)")
        }
    }

    /// `~/Library/Application Support/Solitude/solitude.db`, or `$SOLITUDE_STORE`
    /// (handy for trying things out without touching your writing).
    private static func storePath() throws -> String {
        if let path = ProcessInfo.processInfo.environment["SOLITUDE_STORE"] { return path }
        let dir = try FileManager.default
            .url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("Solitude", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("solitude.db").path
    }
}
