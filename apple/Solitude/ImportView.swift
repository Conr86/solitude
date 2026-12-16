import AppKit
import SolitudeCore
import SwiftUI

/// A vault being imported: what's in it, and what the user has chosen to do
/// with its folders and outlines.
@MainActor @Observable
final class VaultImport {
    enum Role: Hashable {
        case folder, world, outlines
    }

    let path: String
    let scan: VaultScan
    /// What each top-level folder becomes.
    var roles: [String: Role] = [:]
    /// The project (a `VaultProject.path`) each outline goes in; `nil` for one of its own.
    var outlineProjects: [String: String] = [:]

    init(path: String, scan: VaultScan) {
        self.path = path
        self.scan = scan
        // Guesses for the user to check: a folder called Outlines holds
        // outlines, and a folder of subfolders with no stories is a world.
        for folder in scan.folders {
            roles[folder.name] = if folder.name.caseInsensitiveCompare("Outlines") == .orderedSame,
                                    !roles.values.contains(.outlines) {
                .outlines
            } else if folder.projects == 0, folder.hasSubfolders {
                .world
            } else {
                .folder
            }
        }
        for note in outlinesFolder?.notes ?? [] {
            outlineProjects[note] = projects.first {
                $0.title.caseInsensitiveCompare(note) == .orderedSame
            }?.path
        }
    }

    func setRole(_ role: Role, of folder: String) {
        // One folder of outlines at most.
        if role == .outlines {
            for (name, r) in roles where r == .outlines { roles[name] = .folder }
        }
        roles[folder] = role
    }

    var outlinesFolder: VaultFolder? {
        scan.folders.first { roles[$0.name] == .outlines }
    }

    /// The projects an outline can go in: those not inside a world.
    var projects: [VaultProject] {
        scan.projects.filter { project in
            project.folder.map { roles[$0] != .world } ?? true
        }
    }

    var plan: ImportPlan {
        let outlines = outlinesFolder
        let eligible = Set(projects.map(\.path))
        return ImportPlan(
            path: path,
            worlds: scan.folders.map(\.name).filter { roles[$0] == .world },
            outlines: outlines?.name,
            outlineProjects: (outlines?.notes ?? []).map { note in
                OutlineChoice(outline: note, project: outlineProjects[note].flatMap { eligible.contains($0) ? $0 : nil })
            })
    }
}

/// Asks what each of a vault's top-level folders is, and which project each
/// outline belongs to.
struct ImportView: View {
    @Bindable var vault: VaultImport
    let cancel: () -> Void
    let start: (ImportPlan) -> Void

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    ForEach(vault.scan.folders, id: \.name) { folder in
                        Picker(selection: Binding(get: { vault.roles[folder.name] ?? .folder },
                                                  set: { vault.setRole($0, of: folder.name) })) {
                            Text("Folder").tag(VaultImport.Role.folder)
                            Text("World").tag(VaultImport.Role.world)
                            Text("Outlines").tag(VaultImport.Role.outlines)
                        } label: {
                            Text(folder.name)
                            Text(detail(folder))
                        }
                    }
                } header: {
                    Text("Import “\(vault.scan.name)”")
                } footer: {
                    Text("Longform projects become projects, with their scenes as the manuscript. A world holds reference material, like characters and places, and its subfolders are kept.")
                        .foregroundStyle(.secondary)
                }

                if let outlines = vault.outlinesFolder, !outlines.notes.isEmpty {
                    Section {
                        ForEach(outlines.notes, id: \.self) { note in
                            Picker(note, selection: $vault.outlineProjects[note]) {
                                Text("Its own project").tag(String?.none)
                                Divider()
                                ForEach(vault.projects, id: \.path) { project in
                                    Text(project.title).tag(Optional(project.path))
                                }
                            }
                        }
                    } header: {
                        Text("Outlines")
                    } footer: {
                        Text("Each outline goes first in its project, outside the manuscript.")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: cancel)
                    .keyboardShortcut(.cancelAction)
                Button("Import") { start(vault.plan) }
                    .keyboardShortcut(.defaultAction)
            }
            .padding()
        }
        .frame(width: 480, height: 560)
    }

    private func detail(_ folder: VaultFolder) -> String {
        var parts: [String] = []
        if folder.projects > 0 {
            parts.append(folder.projects == 1 ? "1 project" : "\(folder.projects) projects")
        }
        if !folder.notes.isEmpty {
            parts.append(folder.notes.count == 1 ? "1 note" : "\(folder.notes.count) notes")
        }
        if folder.hasSubfolders { parts.append("subfolders") }
        return parts.isEmpty ? "Empty" : parts.joined(separator: ", ")
    }
}

extension ImportSummary {
    /// "Imported 9 projects, 1 world, …", then any warnings.
    var message: String {
        func count(_ n: UInt64, _ one: String, _ many: String) -> String? {
            n == 0 ? nil : "\(n) \(n == 1 ? one : many)"
        }
        let made = [count(projects, "project", "projects"), count(worlds, "world", "worlds"),
                    count(folders, "folder", "folders"), count(documents, "document", "documents")]
            .compactMap { $0 }
        var text = made.isEmpty ? "The vault had nothing to import." : "Imported " + ListFormatter.localizedString(byJoining: made) + "."
        if !warnings.isEmpty {
            text += "\n\n" + shortList(warnings)
        }
        return text
    }
}

/// The first few warnings, one a line, short enough for an alert.
func shortList(_ warnings: [String]) -> String {
    let shown = warnings.prefix(8)
    let more = warnings.count - shown.count
    return shown.joined(separator: "\n") + (more > 0 ? "\n…and \(more) more." : "")
}
