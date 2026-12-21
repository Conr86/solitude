import SwiftUI

/// Lists the backups, newest first, and restores the one chosen. Present it
/// with `onDismiss` calling `Backups.finishRestore()`: the app can only quit
/// to finish the restore once this sheet has closed.
struct RestoreBackupView: View {
    let backups: Backups
    let done: () -> Void

    @State private var list: [Backups.Backup] = []
    @State private var selection: URL?
    @State private var confirming = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Restore a Backup")
                .font(.headline)
            Text("Choose a backup to go back to. Solitude backs up your writing as it is now first, then reopens with the backup.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if list.isEmpty {
                ContentUnavailableView("No Backups", systemImage: "clock.arrow.circlepath",
                                       description: Text("There are no backups in \(backups.folder.lastPathComponent) yet."))
                    .frame(height: 240)
            } else {
                List(list, selection: $selection) { backup in
                    Row(backup: backup)
                }
                .frame(height: 240)
            }

            if let error {
                Text(error).foregroundStyle(.red)
            }

            HStack {
                if backups.restoring {
                    ProgressView().controlSize(.small)
                    Text("Backing up and reopening…").foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel", role: .cancel, action: done)
                    .keyboardShortcut(.cancelAction)
                Button("Restore…") { confirming = true }
                    .keyboardShortcut(.defaultAction)
                    .disabled(chosen == nil || backups.restoring)
            }
        }
        .padding(20)
        .frame(width: 440)
        .onAppear { list = backups.all }
        .alert(chosen.map { "Restore the backup from \(Self.format($0.date))?" } ?? "",
               isPresented: $confirming, presenting: chosen) { backup in
            Button("Restore") { restore(backup) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Everything you've written since then will be replaced. Solitude backs up your writing first, so you can restore that to undo this.")
        }
    }

    private var chosen: Backups.Backup? {
        list.first { $0.url == selection }
    }

    private func restore(_ backup: Backups.Backup) {
        error = nil
        Task {
            do {
                try await backups.restore(backup)
                done()
            } catch {
                self.error = "Couldn't restore: \(error.localizedDescription)"
            }
        }
    }

    static func format(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .shortened)
    }

    private struct Row: View {
        let backup: Backups.Backup

        var body: some View {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(backup.date.formatted(.dateTime.weekday(.wide).day().month().hour().minute()))
                    Text(backup.date.formatted(.relative(presentation: .named)))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if backup.beforeRestore {
                    Text("Before restore")
                        .font(.caption)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.quaternary, in: Capsule())
                }
            }
            .padding(.vertical, 2)
        }
    }
}
