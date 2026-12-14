import AppKit
import Foundation
import Observation
import SolitudeCore
import SwiftUI

/// Copies the store into a backup folder: at launch, every hour while the
/// app runs, on quit, and on request. Each backup is one complete SQLite file,
/// so the folder can be anywhere, including iCloud Drive or Dropbox (unlike
/// the live store, which must stay on a local disk).
///
/// Keeps the 10 newest backups, plus the newest of each day for 30 days.
@MainActor @Observable
final class Backups {
    /// Where backups go when the user hasn't chosen: next to the store.
    let defaultFolder: URL
    private(set) var folder: URL
    private(set) var lastBackup: Date?
    private(set) var lastError: String?
    private(set) var running = false

    private var store: Store?
    private var schedule: Task<Void, Never>?

    // Debug builds share the installed app's preferences, so they keep their own.
    #if DEBUG
    private static let folderKey = "debugBackupFolder"
    #else
    private static let folderKey = "backupFolder"
    #endif
    private static let interval: Duration = .seconds(60 * 60)
    private static let keepNewest = 10
    private static let keepDays = 30

    init(storeDirectory: URL) {
        defaultFolder = storeDirectory.appendingPathComponent("Backups", isDirectory: true)
        folder = UserDefaults.standard.string(forKey: Self.folderKey)
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? defaultFolder
        lastBackup = existing().first?.date
    }

    /// Backs up now, then every hour.
    func start(_ store: Store) {
        self.store = store
        schedule?.cancel()
        schedule = Task { [weak self] in
            await self?.backUp()
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.interval)
                if Task.isCancelled { break }
                await self?.backUp()
            }
        }
    }

    func backUp() async {
        guard let store, !running else { return }
        running = true
        defer { running = false }
        let now = Date()
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appendingPathComponent("Solitude \(Self.stamp.string(from: now)).db")
            guard !FileManager.default.fileExists(atPath: file.path) else { return } // same second
            try await store.backUp(path: file.path)
            lastBackup = now
            lastError = nil
            prune(now: now)
        } catch {
            lastError = "\(error)"
            NSLog("Solitude: backup failed: %@", "\(error)")
        }
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = folder
        panel.message = "Choose where Solitude keeps backups of your writing."
        panel.prompt = "Choose"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        folder = url
        UserDefaults.standard.set(url.path, forKey: Self.folderKey)
        lastBackup = existing().first?.date
        Task { await backUp() }
    }

    func showInFinder() {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.activateFileViewerSelecting([existing().first?.url ?? folder])
    }

    // MARK: Private

    /// `Solitude 2026-12-15 093012.db`: sorts by name in Finder, and is read back to prune.
    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HHmmss"
        return f
    }()

    /// This app's backups in the folder, newest first. Other files are ignored.
    private func existing() -> [(url: URL, date: Date)] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.compactMap { url in
            let name = url.lastPathComponent
            guard name.hasPrefix("Solitude "), name.hasSuffix(".db"),
                  let date = Self.stamp.date(from: String(name.dropFirst(9).dropLast(3)))
            else { return nil }
            return (url, date)
        }
        .sorted { $0.date > $1.date }
    }

    private func prune(now: Date) {
        let backups = existing()
        var keep = Set(backups.prefix(Self.keepNewest).map(\.url))
        let cutoff = Calendar.current.date(byAdding: .day, value: -Self.keepDays, to: now) ?? now
        var days = Set<Date>()
        for backup in backups where backup.date >= cutoff {
            if days.insert(Calendar.current.startOfDay(for: backup.date)).inserted {
                keep.insert(backup.url)
            }
        }
        for backup in backups where !keep.contains(backup.url) {
            try? FileManager.default.removeItem(at: backup.url)
        }
    }
}

struct SettingsView: View {
    let backups: Backups

    var body: some View {
        Form {
            Section {
                LabeledContent("Back up to") {
                    VStack(alignment: .trailing, spacing: 6) {
                        Text(backups.folder.path(percentEncoded: false))
                            .lineLimit(2)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                        HStack {
                            Button("Show in Finder") { backups.showInFinder() }
                            Button("Choose…") { backups.chooseFolder() }
                        }
                    }
                }
                LabeledContent("Last backup") {
                    if let error = backups.lastError {
                        Text(error).foregroundStyle(.red)
                    } else if let date = backups.lastBackup {
                        Text(date, format: .dateTime.day().month().hour().minute())
                    } else {
                        Text("Never")
                    }
                }
            } footer: {
                Text("Solitude saves a copy of all your writing when it opens, every hour, and when it quits. It keeps the 10 newest copies and one a day for 30 days. Each copy is a single file, so the folder can be in iCloud Drive, Dropbox or on another drive.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
    }
}
