import Foundation

/// Restoring a backup replaces the store's files, which can only happen while
/// the store is closed. So the app asks for a restore, quits, and does it at
/// the next launch, before it opens the store.
///
/// The request is a small file next to the store (`solitude.db.restore`), not
/// a preference, so it belongs to that store alone.
enum PendingRestore {
    struct Request: Codable, Equatable {
        /// The backup to put in place.
        var backup: String
        /// The copy of the writing made just before, so it can be put back.
        var before: String?
    }

    enum Failure: LocalizedError {
        case notABackup(String)

        var errorDescription: String? {
            switch self {
            case .notABackup(let path): "“\(path)” isn't a Solitude backup."
            }
        }
    }

    static func marker(for store: URL) -> URL {
        store.appendingPathExtension("restore")
    }

    static func request(_ request: Request, store: URL) throws {
        try JSONEncoder().encode(request).write(to: marker(for: store), options: .atomic)
    }

    static func cancel(store: URL) {
        try? FileManager.default.removeItem(at: marker(for: store))
    }

    /// Puts the requested backup in place of the store, if one was asked for.
    /// Call before the store is opened. Returns the request that was carried
    /// out. A request is tried once: if it fails, the store is left as it was
    /// and the error is thrown.
    static func apply(store: URL) throws -> Request? {
        let marker = marker(for: store)
        guard let data = try? Data(contentsOf: marker) else { return nil }
        defer { try? FileManager.default.removeItem(at: marker) }
        let request = try JSONDecoder().decode(Request.self, from: data)

        let fm = FileManager.default
        let backup = URL(fileURLWithPath: request.backup)
        guard isSQLite(backup) else { throw Failure.notABackup(request.backup) }
        // Copied next to the store first, so the store is only replaced once
        // the copy is complete (the backup may be on another drive, or in iCloud).
        let incoming = store.appendingPathExtension("restoring")
        try? fm.removeItem(at: incoming)
        try fm.copyItem(at: backup, to: incoming)
        // SQLite would replay the old store's journal onto the backup, so it
        // goes first. What's in it is in the copy made before restoring.
        for suffix in ["-wal", "-shm"] {
            let path = store.path + suffix
            if fm.fileExists(atPath: path) { try fm.removeItem(atPath: path) }
        }
        guard rename(incoming.path, store.path) == 0 else {
            let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            try? fm.removeItem(at: incoming)
            throw error
        }
        return request
    }

    /// Whether the file starts like an SQLite database.
    static func isSQLite(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: 16)) == Data("SQLite format 3\0".utf8)
    }
}
