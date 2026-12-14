import AppKit
import SolitudeCore
import SwiftUI

@main
struct SolitudeApp: App {
    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate

    var body: some Scene {
        Window("Solitude", id: "main") {
            ContentView(model: appDelegate.model)
        }
        .defaultSize(width: 1180, height: 780)
        .commands {
            TextEditingCommands()
            SidebarCommands()
            CommandGroup(replacing: .newItem) {
                NewNodeButtons(model: appDelegate.model)
            }
            CommandGroup(replacing: .importExport) {
                Button("Import Obsidian Vault…") { appDelegate.model.chooseVault() }
                    .disabled(appDelegate.model.tree == nil || appDelegate.model.importing)
            }
            CommandGroup(after: .saveItem) {
                Button("Back Up Now") { Task { await appDelegate.model.backups.backUp() } }
                    .disabled(appDelegate.model.store == nil || appDelegate.model.backups.running)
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

struct ContentView: View {
    @Bindable var model: AppModel

    var body: some View {
        Group {
            switch model.state {
            case .loading:
                Color.clear
            case .ready:
                NavigationSplitView {
                    SidebarView(model: model)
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
                    detail
                }
            case .failed(let message):
                ContentUnavailableView("Couldn't open your writing",
                                       systemImage: "exclamationmark.triangle",
                                       description: Text(message))
            }
        }
        .frame(minWidth: 640, minHeight: 320)
        .navigationTitle(selectedTitle)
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
            EditorView(document: document)
                .id(document.id())
                .ignoresSafeArea(edges: .bottom)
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
