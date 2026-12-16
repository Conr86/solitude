import AppKit
import SolitudeCore
import SwiftUI
import UniformTypeIdentifiers

/// Exporting to Markdown: asks where, has the core write it, then shows it in Finder.
extension AppModel {
    /// What the File menu exports: the open project, or the one the selection is in.
    var exportableProject: Node? {
        project.flatMap { outline.node($0) } ?? selectedProject
    }

    func hasManuscript(_ project: String) -> Bool {
        outline.nodes.contains { $0.manuscript && outline.project(containing: $0.id)?.id == project }
    }

    /// Saves a project's manuscript as one Markdown file.
    func exportManuscript(of id: String) {
        guard let tree, !exporting, let node = outline.node(id) else { return }
        let panel = NSSavePanel()
        panel.title = "Export Manuscript"
        panel.message = "Export the manuscript of “\(node.title)” as one Markdown file."
        panel.prompt = "Export"
        panel.nameFieldStringValue = node.title.replacingOccurrences(of: "/", with: "-")
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.canSelectHiddenExtension = true
        panel.isExtensionHidden = false
        let options = NSHostingView(rootView: ManuscriptExportOptions())
        options.frame.size = options.fittingSize
        panel.accessoryView = options
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let titles = UserDefaults.standard.object(forKey: PreferenceKey.exportTitles) as? Bool ?? true
        export { try await tree.exportManuscript(project: id, path: url.path, titles: titles) }
    }

    /// Saves everything in a project, world or folder as Markdown files, in a
    /// new folder where the user chooses.
    func exportFiles(of id: String) {
        guard let tree, !exporting, let node = outline.node(id) else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.message = "Choose where to put a new folder holding “\(node.title)” as Markdown files."
        panel.prompt = "Export Here"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        export { try await tree.exportFiles(id: id, into: url.path) }
    }

    private func export(_ write: @escaping () async throws -> ExportSummary) {
        exporting = true
        Task {
            defer { exporting = false }
            do {
                let summary = try await write()
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: summary.path)])
                if !summary.warnings.isEmpty {
                    errorMessage = "Not everything was exported.\n\n" + shortList(summary.warnings)
                }
            } catch {
                fail(error)
            }
        }
    }
}

/// In the save panel for a manuscript.
private struct ManuscriptExportOptions: View {
    @AppStorage(PreferenceKey.exportTitles) private var titles = true

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle("Use titles as headings", isOn: $titles)
            Text("For folders, and documents that don’t start with a heading. When off, scene breaks separate documents instead.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(width: 380, alignment: .leading)
        .padding()
    }
}

/// Export commands, for the File menu.
struct ExportButtons: View {
    let model: AppModel

    var body: some View {
        let project = model.exportableProject
        Button("Export Manuscript…") { if let project { model.exportManuscript(of: project.id) } }
            .keyboardShortcut("e", modifiers: [.command, .shift])
            .disabled(model.exporting || !(project.map { model.hasManuscript($0.id) } ?? false))
        Button("Export Project as Files…") { if let project { model.exportFiles(of: project.id) } }
            .disabled(model.exporting || project == nil)
    }
}
