import AppKit
import Foundation
import Observation
import SolitudeCore

/// Opens the store and the workspace tree, tracks the selected node, and opens
/// the selected document. Every change to the tree goes through here.
@MainActor @Observable
final class AppModel {
    enum State {
        case loading
        case ready
        case failed(String)
    }

    private(set) var state = State.loading
    private(set) var store: Store?
    private(set) var tree: WorkspaceTree?
    /// The tree as last read from the core.
    private(set) var outline = Outline(nodes: [])
    /// The selected node's tree ID.
    private(set) var selection: String?
    /// The project that fills the sidebar, or `nil` for the whole tree.
    private(set) var project: String?
    /// The selected document, once it has opened.
    private(set) var document: Document?
    /// Every document's word count, and the words written this session.
    private(set) var wordCounts = WordCounts()
    private var recount: Task<Void, Never>?
    /// A node whose title the sidebar should start editing (just created).
    var renaming: String?
    /// The last thing that went wrong, for an alert.
    var errorMessage: String?
    /// A vault the user is choosing how to import.
    var vaultImport: VaultImport?
    /// Set while a vault is being imported.
    private(set) var importing = false
    /// Set while an export is being written.
    var exporting = false
    /// What the last import made, for an alert.
    var importMessage: String?
    /// Set while the user is choosing a backup to restore.
    var choosingBackup = false
    /// What the restore done at launch put back, for an alert.
    var restoreMessage: String?

    /// Backs up the store, once it's open.
    let backups = Backups(storePath: AppModel.storePath)

    private static let selectionKey = "selectedNode"
    private static let projectKey = "openProject"
    /// The document last open in each project, by the project's tree ID.
    private static let lastDocumentsKey = "lastDocuments"

    func load() async {
        guard case .loading = state else { return }
        do {
            try FileManager.default.createDirectory(at: Self.storeDirectory, withIntermediateDirectories: true)
            restoreRequested()
            let store = try await Store.open(path: Self.storePath)
            self.store = store
            backups.start(store)
            let workspace = if let first = try await store.workspaces().first {
                first
            } else {
                try await store.createWorkspace(name: "Writing")
            }
            let tree = try await store.openWorkspace(workspaceId: workspace.id)
            self.tree = tree
            // Documents written before there was a tree (or left unnamed by a
            // crash) become top-level documents, so no text is unreachable.
            _ = try await tree.adoptOrphans()
            refresh()
            project = UserDefaults.standard.string(forKey: Self.projectKey)
                .flatMap { outline.node($0) }.flatMap { $0.kind == .project ? $0.id : nil }
            let saved = UserDefaults.standard.string(forKey: Self.selectionKey)
            let initial = saved.flatMap { outline.node($0) }
                ?? outline.nodes.first { $0.kind == .document }
            select(initial?.id)
            state = .ready
            await countNewDocuments()
        } catch CoreError.NewerStore {
            state = .failed("It was last opened by a newer version of Solitude. Nothing has been changed. Update Solitude to open it.")
        } catch {
            state = .failed("\(error)")
        }
    }

    // MARK: Selection

    func select(_ id: String?) {
        guard id != selection else { return }
        countOpenDocument() // its last edits, before it closes
        selection = id
        UserDefaults.standard.set(id, forKey: Self.selectionKey)
        if let id { selected(id) }
        guard let id, let docId = outline.node(id)?.docId, let store else {
            document = nil
            return
        }
        if document?.id() == docId { return }
        document = nil
        Task {
            do {
                let opened = try await store.openDocument(id: docId)
                // Only if it's still what's selected.
                guard self.selection == id else { return }
                self.wordCounts.found(docId, Int(opened.wordCount()))
                self.document = opened
            } catch {
                self.errorMessage = "Couldn't open “\(self.outline.node(id)?.title ?? "")”: \(error)"
            }
        }
    }

    private func selected(_ id: String) {
        // The selection is always on show: going elsewhere leaves the project.
        if let project, !outline.project(project, shows: id) { closeProject() }
        if outline.node(id)?.kind == .document, let home = outline.project(containing: id) {
            var last = UserDefaults.standard.dictionary(forKey: Self.lastDocumentsKey) ?? [:]
            last[home.id] = id
            UserDefaults.standard.set(last, forKey: Self.lastDocumentsKey)
        }
    }

    /// Fills the sidebar with one project and its world. Keeps the open
    /// document if it's in there, and otherwise picks up where the project was left.
    func openProject(_ id: String) {
        guard outline.node(id)?.kind == .project else { return }
        project = id
        UserDefaults.standard.set(id, forKey: Self.projectKey)
        if let selection, outline.project(id, shows: selection) { return }
        let last = UserDefaults.standard.dictionary(forKey: Self.lastDocumentsKey)?[id] as? String
        let resumed = last.flatMap { outline.project(containing: $0)?.id == id ? $0 : nil }
        select(resumed ?? outline.firstDocument(in: id)?.id)
    }

    /// Goes back to the whole tree. The open document stays open.
    func closeProject() {
        project = nil
        UserDefaults.standard.removeObject(forKey: Self.projectKey)
    }

    /// The project that is selected, or that the selection is in.
    var selectedProject: Node? {
        guard let selection, let node = outline.node(selection) else { return nil }
        return node.kind == .project ? node : outline.project(containing: selection)
    }

    /// Opens the manuscript document before or after the selected one.
    func openChapter(_ chapter: Node?) {
        if let chapter { select(chapter.id) }
    }

    /// The chapters either side of the selected one.
    var chapters: (previous: Node?, next: Node?) {
        selection.map { outline.chapters(around: $0) } ?? (nil, nil)
    }

    // MARK: Word counts

    /// Call after each edit to the open document. Counts again shortly, at
    /// most five times a second.
    func documentEdited() {
        guard recount == nil else { return }
        recount = Task {
            try? await Task.sleep(for: .milliseconds(200))
            countOpenDocument()
        }
    }

    /// Starts counting the session's words from zero.
    func startSession() {
        countOpenDocument()
        wordCounts.startSession()
    }

    private func countOpenDocument() {
        recount?.cancel()
        recount = nil
        if let document { wordCounts.changed(document.id(), Int(document.wordCount())) }
    }

    /// Counts the documents that haven't been counted yet: all of them at
    /// launch, and the new ones after an import.
    private func countNewDocuments() async {
        guard let store else { return }
        let ids = outline.nodes.compactMap(\.docId).filter { wordCounts.words[$0] == nil }
        guard !ids.isEmpty else { return }
        do {
            let counts = try await store.wordCounts(ids: ids)
            wordCounts.found(counts.mapValues { Int($0) })
        } catch {
            NSLog("Solitude: couldn't count words: %@", "\(error)")
        }
    }

    // MARK: Changes

    /// Where a new node goes.
    struct Placement {
        var parent: String?
        var index: UInt64 = .max
        /// Set to override what the core does, which is to start everything
        /// made in a project in its manuscript.
        var inManuscript: Bool?
    }

    /// Creates a node, selects it and starts renaming it.
    func create(_ kind: NodeKind, at place: Placement) async {
        guard let tree else { return }
        do {
            let id = try await tree.create(kind: kind, title: Self.untitled(kind), parent: place.parent, index: place.index)
            if let flag = place.inManuscript { try tree.setInManuscript(id: id, inManuscript: flag) }
            refresh()
            if let docId = outline.node(id)?.docId { wordCounts.found(docId, 0) }
            select(id)
            renaming = id
        } catch {
            fail(error)
        }
    }

    /// Creates a node next to the selection: inside it if it's a container
    /// that allows this kind, after it otherwise, or at the top level.
    func createNearSelection(_ kind: NodeKind) async {
        await create(kind, at: placement(for: kind, near: selection))
    }

    /// Where a new node of `kind` goes when made from `id`'s context.
    func placement(for kind: NodeKind, near id: String?) -> Placement {
        guard let tree else { return Placement() }
        guard let id, let node = outline.node(id) else {
            return Placement(parent: tree.canCreate(kind: kind, parent: project) ? project : nil)
        }
        if node.kind != .document, tree.canCreate(kind: kind, parent: id) {
            return Placement(parent: id)
        }
        if tree.canCreate(kind: kind, parent: node.parent) {
            // Next to a note, a new document is a note too.
            let besideNote = outline.project(containing: id) != nil && !node.inManuscript
            return Placement(parent: node.parent, index: UInt64(outline.index(of: id) + 1),
                             inManuscript: besideNote ? false : nil)
        }
        return Placement()
    }

    func canCreate(_ kind: NodeKind, in parent: String?) -> Bool {
        tree?.canCreate(kind: kind, parent: parent) ?? false
    }

    func rename(_ id: String, to title: String) {
        perform { try $0.rename(id: id, title: title) }
    }

    func setInManuscript(_ id: String, _ value: Bool) {
        perform { try $0.setInManuscript(id: id, inManuscript: value) }
    }

    func setWorld(of project: String, to world: String?) {
        perform { try $0.setWorld(project: project, world: world) }
    }

    func canMove(_ id: String, to parent: String?) -> Bool {
        tree?.canMove(id: id, parent: parent) ?? false
    }

    /// Moves a node so it ends up at `index` among `parent`'s children, and
    /// in or out of the manuscript if `inManuscript` says.
    func move(_ id: String, to parent: String?, at index: UInt64, inManuscript: Bool? = nil) {
        perform {
            try $0.moveNode(id: id, parent: parent, index: index)
            if let inManuscript { try $0.setInManuscript(id: id, inManuscript: inManuscript) }
        }
    }

    func delete(_ id: String) {
        perform { try $0.delete(id: id) }
    }

    // MARK: Import

    /// Asks for an Obsidian vault, then for how to import it.
    func chooseVault() {
        guard tree != nil, !importing else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.message = "Choose an Obsidian vault to import."
        panel.prompt = "Choose Vault"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            do {
                let scan = try await scanVault(path: url.path)
                vaultImport = VaultImport(path: url.path, scan: scan)
            } catch {
                fail(error)
            }
        }
    }

    func importVault(_ plan: ImportPlan) async {
        guard let tree, !importing else { return }
        vaultImport = nil
        importing = true
        defer { importing = false }
        do {
            let summary = try await tree.importVault(plan: plan)
            refresh()
            closeProject() // what came in is in the whole tree
            importMessage = summary.message
            await countNewDocuments()
        } catch {
            fail(error)
        }
    }

    /// Writes every unsaved edit, then backs up. Called before quitting.
    func flush() async {
        do {
            try await store?.flush()
        } catch {
            NSLog("Solitude: couldn't save before quitting: %@", "\(error)")
        }
        await backups.backUp()
    }

    // MARK: Private

    /// Puts a backup in place of the store, if the user chose one before the
    /// app last quit.
    private func restoreRequested() {
        do {
            guard let done = try PendingRestore.apply(store: URL(fileURLWithPath: Self.storePath)) else { return }
            let when = { (path: String) in
                Backups.date(of: URL(fileURLWithPath: path))
                    .map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "?"
            }
            restoreMessage = "Your writing is as it was on \(when(done.backup))."
                + (done.before.map { " To undo this, restore the backup from \(when($0)), marked “before restore”." } ?? "")
        } catch {
            errorMessage = "Couldn't restore the backup, so your writing is as it was: \(error.localizedDescription)"
        }
    }

    private func perform(_ change: (WorkspaceTree) throws -> Void) {
        guard let tree else { return }
        do {
            try change(tree)
        } catch {
            fail(error)
        }
        refresh()
    }

    private func refresh() {
        guard let tree else { return }
        outline = Outline(nodes: tree.nodes())
        if let project, outline.node(project) == nil { closeProject() }
        if let selection, outline.node(selection) == nil { select(nil) }
    }

    func fail(_ error: Error) {
        errorMessage = switch error {
        case CoreError.NotAllowed(let reason):
            reason.prefix(1).uppercased() + reason.dropFirst() + "."
        case CoreError.Unreadable(let title, let message):
            "Couldn't read “\(title)”, so nothing was exported: \(message)"
        case CoreError.Write(let path, let message):
            "Couldn't write “\(path)”: \(message)"
        default:
            "\(error)"
        }
    }

    private static func untitled(_ kind: NodeKind) -> String {
        switch kind {
        case .project: "Untitled Project"
        case .world: "Untitled World"
        case .folder: "Untitled Folder"
        case .document: "Untitled"
        }
    }

    /// `~/Library/Application Support/Solitude/solitude.db`, or `$SOLITUDE_STORE`
    /// (handy for trying things out without touching your writing). Debug
    /// builds use `Solitude Debug` instead, so working on the app never
    /// touches the writing in the installed one.
    static var storePath: String {
        if let path = ProcessInfo.processInfo.environment["SOLITUDE_STORE"] { return path }
        return storeDirectory.appendingPathComponent("solitude.db").path
    }

    /// The folder holding the store, and by default its backups.
    static var storeDirectory: URL {
        if let path = ProcessInfo.processInfo.environment["SOLITUDE_STORE"] {
            return URL(fileURLWithPath: path).deletingLastPathComponent()
        }
        #if DEBUG
        let name = "Solitude Debug"
        #else
        let name = "Solitude"
        #endif
        return URL.applicationSupportDirectory.appendingPathComponent(name, isDirectory: true)
    }
}
