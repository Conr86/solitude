import AppKit
import SolitudeCore
import Sparkle
import SwiftUI

@main
struct SolitudeApp: App {
    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate
    @AppStorage(PreferenceKey.typewriter) private var typewriter = false

    var body: some Scene {
        Window("Solitude", id: "main") {
            ContentView(model: appDelegate.model)
        }
        .defaultSize(width: 1180, height: 780)
        .commands {
            TextEditingCommands()
            SidebarCommands()
            CommandGroup(after: .appInfo) {
                #if !DEBUG
                Button("Check for Updates…") { appDelegate.updater.checkForUpdates(nil) }
                #endif
                Button("Acknowledgements") {
                    if let notices = Bundle.main.url(forResource: "THIRD-PARTY-NOTICES", withExtension: "txt") {
                        NSWorkspace.shared.open(notices)
                    }
                }
            }
            CommandGroup(replacing: .newItem) {
                NewNodeButtons(model: appDelegate.model)
            }
            CommandGroup(after: .sidebar) {
                Toggle("Typewriter Scrolling", isOn: $typewriter)
                    .keyboardShortcut("t", modifiers: [.command, .option])
                Divider()
            }
            CommandMenu("Go") {
                ChapterButtons(model: appDelegate.model)
                Divider()
                ProjectButtons(model: appDelegate.model)
            }
            CommandGroup(replacing: .importExport) {
                Button("Import Obsidian Vault…") { appDelegate.model.chooseVault() }
                    .disabled(appDelegate.model.tree == nil || appDelegate.model.importing)
                Divider()
                ExportButtons(model: appDelegate.model)
            }
            CommandGroup(after: .saveItem) {
                Button("Back Up Now") { Task { await appDelegate.model.backups.backUp() } }
                    .disabled(appDelegate.model.store == nil || appDelegate.model.backups.running)
                Button("Restore Backup…") { appDelegate.model.choosingBackup = true }
                    .disabled(appDelegate.model.store == nil || appDelegate.model.backups.restoring)
            }
        }
        Settings {
            SettingsView(backups: appDelegate.model.backups)
        }
    }
}

/// New Document, Folder, Project and World, placed next to the selection.
struct NewNodeButtons: View {
    let model: AppModel

    var body: some View {
        Button("New Document") { create(.document) }
            .keyboardShortcut("n")
        Button("New Folder") { create(.folder) }
            .keyboardShortcut("n", modifiers: [.command, .shift])
        Divider()
        Button("New Project") { create(.project) }
        Button("New World") { create(.world) }
    }

    private func create(_ kind: NodeKind) {
        Task { await model.createNearSelection(kind) }
    }
}

/// Previous and Next Chapter, for the menu bar.
struct ChapterButtons: View {
    let model: AppModel

    var body: some View {
        let (previous, next) = model.chapters
        Button("Previous Chapter") { model.openChapter(previous) }
            .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
            .disabled(previous == nil)
        Button("Next Chapter") { model.openChapter(next) }
            .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
            .disabled(next == nil)
    }
}

/// Open Project and All Writing, for the menu bar.
struct ProjectButtons: View {
    let model: AppModel

    var body: some View {
        Button("Open Project") { if let project = model.selectedProject { model.openProject(project.id) } }
            .keyboardShortcut(.downArrow, modifiers: [.command, .option])
            .disabled(model.project != nil || model.selectedProject == nil)
        Button("All Writing") { model.closeProject() }
            .keyboardShortcut(.upArrow, modifiers: [.command, .option])
            .disabled(model.project == nil)
    }
}

struct ContentView: View {
    @Bindable var model: AppModel
    @AppStorage(PreferenceKey.theme) private var theme = Theme.system
    private var editor = EditorPreferences()

    var body: some View {
        Group {
            switch model.state {
            case .loading:
                Color.clear
            case .ready:
                NavigationSplitView {
                    VStack(spacing: 0) {
                        ProjectHeader(model: model)
                        SidebarView(model: model)
                        SessionBar(model: model)
                    }
                        .navigationSplitViewColumnWidth(min: 180, ideal: 240, max: 400)
                        .toolbar {
                            ToolbarItem {
                                Menu {
                                    NewNodeButtons(model: model)
                                } label: {
                                    Label("New", systemImage: "plus")
                                }
                            }
                        }
                } detail: {
                    VStack(spacing: 0) {
                        detail.frame(maxWidth: .infinity, maxHeight: .infinity)
                        EditorBar(model: model)
                    }
                }
            case .failed(let message):
                ContentUnavailableView("Couldn't open your writing",
                                       systemImage: "exclamationmark.triangle",
                                       description: Text(message))
            }
        }
        .frame(minWidth: 640, minHeight: 320)
        .background(FullScreenEnabler())
        .navigationTitle(selectedTitle)
        .onChange(of: theme, initial: true) { theme.apply() }
        .task { await model.load() }
        .alert("Something went wrong",
               isPresented: Binding(get: { model.errorMessage != nil },
                                    set: { if !$0 { model.errorMessage = nil } })) {
            Button("OK") {}
        } message: {
            Text(model.errorMessage ?? "")
        }
        .alert("Import finished",
               isPresented: Binding(get: { model.importMessage != nil },
                                    set: { if !$0 { model.importMessage = nil } })) {
            Button("OK") {}
        } message: {
            Text(model.importMessage ?? "")
        }
        .alert("Backup restored",
               isPresented: Binding(get: { model.restoreMessage != nil },
                                    set: { if !$0 { model.restoreMessage = nil } })) {
            Button("OK") {}
        } message: {
            Text(model.restoreMessage ?? "")
        }
        .sheet(isPresented: $model.choosingBackup, onDismiss: model.backups.finishRestore) {
            RestoreBackupView(backups: model.backups) { model.choosingBackup = false }
        }
        .sheet(isPresented: Binding(get: { model.vaultImport != nil },
                                    set: { if !$0 { model.vaultImport = nil } })) {
            if let vault = model.vaultImport {
                ImportView(vault: vault,
                           cancel: { model.vaultImport = nil },
                           start: { plan in Task { await model.importVault(plan) } })
            }
        }
        .overlay {
            if model.importing {
                ProgressView("Importing…")
                    .padding()
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    @ViewBuilder private var detail: some View {
        if let document = model.document {
            EditorView(document: document, settings: editor.settings,
                       onEdit: { [model] in model.documentEdited() })
                .id(document.id())
        } else if let id = model.selection, model.outline.node(id)?.kind == .document {
            Color.clear // opening
        } else {
            ContentUnavailableView("No Document Selected", systemImage: "doc.text",
                                   description: Text("Choose a document in the sidebar, or press ⌘N to start one."))
        }
    }

    private var selectedTitle: String {
        model.selection.flatMap { model.outline.node($0)?.title } ?? "Solitude"
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()
    #if !DEBUG
    /// Looks for new releases, once the user has agreed to it. The feed and
    /// the key updates are signed with are in Info.plist.
    let updater = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
    #endif

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// Saves and backs up before quitting. Autosave runs within a second of
    /// any edit, so this only ever writes the last moment's typing.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task {
            await model.flush()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
