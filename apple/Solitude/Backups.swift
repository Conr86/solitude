import AppKit
import Foundation
import Observation
import SolitudeCore

/// Copies the store into a backup folder: at launch, every hour while the
/// app runs, on quit, and on request. Each backup is one complete SQLite file,
/// so the folder can be anywhere, including iCloud Drive or Dropbox (unlike
/// the live store, which must stay on a local disk).
///
/// Keeps the 10 newest backups, plus the newest of each day for 30 days.
/// Copies made before restoring a backup are kept for 30 days too.
@MainActor @Observable
final class Backups {
    struct Backup: Identifiable, Equatable {
        var url: URL
        var date: Date
        /// Made just before a restore, to undo it.
        var beforeRestore: Bool
        var id: URL { url }
    }

    /// Where backups go when the user hasn't chosen: next to the store.
    let defaultFolder: URL
    private(set) var folder: URL
    private(set) var lastBackup: Date?
    private(set) var lastError: String?
    private(set) var running = false
    /// Set once a restore is under way: the app is about to quit.
    private(set) var restoring = false

    private let storeURL: URL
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

    init(storePath: String) {
        storeURL = URL(fileURLWithPath: storePath)
        defaultFolder = storeURL.deletingLastPathComponent().appendingPathComponent("Backups", isDirectory: true)
        folder = UserDefaults.standard.string(forKey: Self.folderKey)
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? defaultFolder
        lastBackup = all.first?.date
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
        guard store != nil, !running, !restoring else { return }
        do {
            _ = try await write(beforeRestore: false)
        } catch {
            lastError = "\(error)"
            NSLog("Solitude: backup failed: %@", "\(error)")
        }
    }

    /// Asks for `backup` to replace all the writing. Saves and backs up the
    /// writing as it is first, so the restore can be undone. Then call
    /// `finishRestore()` once no sheet is open (macOS won't quit with one).
    func restore(_ backup: Backup) async throws {
        guard let store, !restoring else { return }
        while running { try await Task.sleep(for: .milliseconds(50)) }
        restoring = true
        do {
            try await store.flush()
            let before = try await write(beforeRestore: true)
            try PendingRestore.request(.init(backup: backup.url.path, before: before.path), store: storeURL)
        } catch {
            PendingRestore.cancel(store: storeURL)
            restoring = false
            throw error
        }
    }

    /// Quits and opens the app again, which puts the backup in place before
    /// opening the store. Does nothing unless `restore` asked for a backup.
    func finishRestore() {
        guard restoring else { return }
        do {
            try Self.relaunchAfterQuitting()
        } catch {
            // Restored at the next launch instead.
            NSLog("Solitude: couldn't reopen after quitting: %@", "\(error)")
        }
        NSApp.terminate(nil)
    }

    /// This app's backups in the folder, newest first. Other files are ignored.
    var all: [Backup] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.compactMap(Self.backup).sorted { $0.date > $1.date }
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
        lastBackup = all.first?.date
        Task { await backUp() }
    }

    func showInFinder() {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.activateFileViewerSelecting([all.first?.url ?? folder])
    }

    // MARK: Private

    /// Writes a backup now. Returns where, or where one was already written this second.
    private func write(beforeRestore: Bool) async throws -> URL {
        guard let store else { throw CancellationError() }
        running = true
        defer { running = false }
        let now = Date()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = "Solitude \(Self.stamp.string(from: now))\(beforeRestore ? Self.beforeRestoreSuffix : "").db"
        let file = folder.appendingPathComponent(name)
        guard !FileManager.default.fileExists(atPath: file.path) else { return file } // same second
        try await store.backUp(path: file.path)
        lastBackup = now
        lastError = nil
        prune(now: now)
        return file
    }

    /// Starts this app again once it has quit: a small shell waits for this
    /// process to end, then opens the app.
    private static func relaunchAfterQuitting() throws {
        var args = [Bundle.main.bundleURL.path]
        // A test copy keeps using its own store.
        if let store = ProcessInfo.processInfo.environment["SOLITUDE_STORE"] {
            args += ["--env", "SOLITUDE_STORE=\(store)"]
        }
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", "while kill -0 \(getpid()) 2>/dev/null; do sleep 0.2; done; exec /usr/bin/open \"$@\"", "sh"] + args
        try shell.run()
    }

    private static let beforeRestoreSuffix = " before restore"

    /// `Solitude 2026-12-15 093012.db`: sorts by name in Finder, and is read back to prune.
    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HHmmss"
        return f
    }()

    /// When a backup file was made, from its name.
    static func date(of url: URL) -> Date? {
        backup(url)?.date
    }

    /// The backup a file is, if it's one of this app's, from its name.
    private static func backup(_ url: URL) -> Backup? {
        let name = url.lastPathComponent
        guard name.hasPrefix("Solitude "), name.hasSuffix(".db") else { return nil }
        var stamp = String(name.dropFirst(9).dropLast(3))
        let beforeRestore = stamp.hasSuffix(beforeRestoreSuffix)
        if beforeRestore { stamp.removeLast(beforeRestoreSuffix.count) }
        guard let date = Self.stamp.date(from: stamp) else { return nil }
        return Backup(url: url, date: date, beforeRestore: beforeRestore)
    }

    private func prune(now: Date) {
        let backups = all
        var keep = Set(backups.prefix(Self.keepNewest).map(\.url))
        let cutoff = Calendar.current.date(byAdding: .day, value: -Self.keepDays, to: now) ?? now
        var days = Set<Date>()
        for backup in backups where backup.date >= cutoff {
            if backup.beforeRestore || days.insert(Calendar.current.startOfDay(for: backup.date)).inserted {
                keep.insert(backup.url)
            }
        }
        for backup in backups where !keep.contains(backup.url) {
            try? FileManager.default.removeItem(at: backup.url)
        }
    }
}
