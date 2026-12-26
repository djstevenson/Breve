import BreveCore
import CloudKit
import SQLiteData
import SwiftUI

/// The bottom of the sidebar: whether iCloud notes are syncing, up to date, or can't sync.
/// Clicking it syncs now.
struct SyncStatusView: View {
    @Dependency(\.breveSyncEngine) private var syncEngine
    @Dependency(\.breveDatabases) private var databases
    @State private var account: CKAccountStatus?
    @State private var lastSynced: Date?
    @State private var error: String?
    /// While syncing: how much is left to send, or how many notes have arrived.
    @State private var progress: String?

    var body: some View {
        Button {
            Task { await syncNow() }
        } label: {
            HStack(spacing: 6) {
                icon
                    .frame(width: 14)
                VStack(alignment: .leading, spacing: 0) {
                    Text(title)
                    if let detail {
                        Text(detail)
                    }
                }
                .lineLimit(1)
                Spacer(minLength: 0)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .help("Sync iCloud notes now")
        // Not `.disabled` while syncing: macOS dims disabled controls, which made the status
        // hard to read. `syncNow` ignores clicks while a sync is running instead.
        .disabled(syncEngine == nil)
        .task {
            await refreshAccount()
            for await _ in NotificationCenter.default.notifications(named: .CKAccountChanged) {
                await refreshAccount()
            }
        }
        .task(id: isSyncing) {
            progress = nil
            guard isSyncing else { return }
            await followProgress()
        }
        .onChange(of: isSyncing) { _, syncing in
            // A new sync replaces the result of the last Sync Now.
            if syncing { error = nil } else { lastSynced = .now }
        }
    }

    private var isSyncing: Bool { syncEngine?.isSynchronizing ?? false }

    @ViewBuilder
    private var icon: some View {
        if isSyncing {
            ProgressView().controlSize(.mini)
        } else if unavailableReason != nil || error != nil {
            Image(systemName: "exclamationmark.icloud")
        } else {
            Image(systemName: "checkmark.icloud")
        }
    }

    private var title: String {
        if syncEngine == nil { return String(localized: "iCloud sync is off") }
        if let unavailableReason { return String(localized: "iCloud unavailable — \(unavailableReason)") }
        if isSyncing { return String(localized: "Syncing…") }
        if error != nil { return String(localized: "Couldn't sync") }
        return String(localized: "Up to date")
    }

    private var detail: String? {
        guard !isSyncing else { return progress }
        if let error { return error }
        guard unavailableReason == nil, let lastSynced else { return nil }
        return String(localized: "Last synced \(lastSynced.formatted(date: .omitted, time: .shortened))")
    }

    /// Why iCloud can't be used, if it can't.
    private var unavailableReason: String? {
        switch account {
        case .available, nil: nil
        case .noAccount: String(localized: "not signed in")
        case .restricted: String(localized: "restricted on this Mac")
        case .temporarilyUnavailable: String(localized: "temporarily unavailable")
        case .couldNotDetermine: String(localized: "status unknown")
        @unknown default: String(localized: "status unknown")
        }
    }

    /// Updates `progress` every second until cancelled (when syncing stops). A first sync can
    /// take a while: uploads count down the records never sent; downloads count the notes
    /// that have arrived since this sync began. CloudKit doesn't say how many are coming.
    private func followProgress() async {
        let synced = databases.synced
        let counts = { () async -> (notes: Int, unsent: Int?)? in
            try? await synced.read { db in
                (try Note.all.fetchCount(db), try? BreveSync.unsentRecordCount(db: db))
            }
        }
        let startNotes = await counts()?.notes ?? 0
        while !Task.isCancelled {
            if let now = await counts() {
                if let unsent = now.unsent, unsent > 0 {
                    progress = String(localized: "Uploading… \(unsent.formatted()) left")
                } else if now.notes > startNotes {
                    progress = String(localized: "Downloading… \((now.notes - startNotes).formatted()) notes so far")
                } else {
                    progress = nil
                }
            }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    private func refreshAccount() async {
        account = try? await CKContainer(identifier: BreveSync.containerIdentifier).accountStatus()
    }

    private func syncNow() async {
        guard let syncEngine, !isSyncing else { return }
        error = nil
        do {
            try await syncEngine.syncChanges()
            lastSynced = .now
        } catch {
            self.error = error.localizedDescription
        }
    }
}
