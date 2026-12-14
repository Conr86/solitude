import AppKit
import SwiftUI

@main
struct SolitudeApp: App {
    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate

    var body: some Scene {
        Window("Solitude", id: "main") {
            ContentView(model: appDelegate.model)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 960, height: 760)
        .commands {
            TextEditingCommands()
        }
    }
}

struct ContentView: View {
    let model: AppModel

    var body: some View {
        Group {
            switch model.state {
            case .loading:
                Color.clear
            case .ready(let document):
                EditorView(document: document)
                    .ignoresSafeArea()
            case .failed(let message):
                ContentUnavailableView("Couldn't open your writing",
                                       systemImage: "exclamationmark.triangle",
                                       description: Text(message))
            }
        }
        .frame(minWidth: 480, minHeight: 320)
        .task { await model.load() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// Saves before quitting. Autosave runs within a second of any edit, so
    /// this only ever writes the last moment's typing.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task {
            await model.flush()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}
