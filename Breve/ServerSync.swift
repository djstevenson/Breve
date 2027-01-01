import BreveCore
import BreveSyncAPI
import Foundation
import Observation
import SQLiteData

/// The sync mode for this run of Breve. Read once at launch: changing it in Settings takes
/// effect when Breve relaunches.
enum AppSync {
    static let settings = SyncSettings.load()
    static var mode: SyncMode { settings.mode }
}

/// Runs sync with the Breve server while Breve is open (server mode only), and keeps the
/// status the sidebar shows.
///
/// It syncs at launch, when Breve comes to the front, a second after local changes, whenever
/// the server's WebSocket says something changed, and every five minutes in case a message
/// was missed.
@MainActor @Observable
final class ServerSync {
    /// The server sync for this run, if the mode is `.server` and it could start.
    private(set) static var shared: ServerSync?
    /// Why server sync couldn't start (no address or token, say), for the status line.
    private(set) static var setupProblem: String?

    private(set) var isSyncing = false
    private(set) var lastSynced: Date?
    private(set) var lastError: String?
    /// Local changes waiting to be sent.
    private(set) var pending = 0

    @ObservationIgnored private let engine: ServerSyncEngine
    @ObservationIgnored private let events: ServerEvents
    @ObservationIgnored private let database: any DatabaseWriter
    /// Keeps the outbox observation alive.
    @ObservationIgnored private var observer: AnyObject?
    @ObservationIgnored private var soon: Task<Void, Never>?
    @ObservationIgnored private var listening: Task<Void, Never>?
    @ObservationIgnored private var polling: Task<Void, Never>?
    /// Syncs in progress (`sync()` calls overlap; the engine runs one cycle at a time).
    @ObservationIgnored private var running = 0

    static let deviceName = Host.current().localizedName ?? "Mac"
    static let pollInterval = Duration.seconds(5 * 60)

    private init(database: any DatabaseWriter, url: URL, token: String) throws {
        self.database = database
        let session = URLSession(configuration: .default)
        engine = try ServerSyncEngine(
            database: database,
            transport: HTTPSyncTransport(baseURL: url, token: token, session: session),
            deviceName: Self.deviceName
        )
        events = ServerEvents(baseURL: url, token: token, session: session)
    }

    /// Starts server sync if that's the mode. Called once, at launch.
    static func startIfNeeded() {
        guard AppSync.mode == .server else { return }
        @Dependency(\.breveDatabases) var databases
        let settings = AppSync.settings
        guard let url = settings.serverURL else {
            setupProblem = String(localized: "No server address — open Settings")
            return
        }
        let token = try? KeychainCredentials().token(for: SyncSettings.credentialKey(for: url))
        guard let token, !token.isEmpty else {
            setupProblem = String(localized: "No device token — open Settings")
            return
        }
        do {
            let sync = try ServerSync(database: databases.synced, url: url, token: token)
            shared = sync
            sync.begin()
        } catch {
            setupProblem = error.localizedDescription
        }
    }

    private func begin() {
        // Called off the main actor; there's only ever the one (shared) instance.
        observer = BreveSync.observeOutbox(in: database) {
            Task { @MainActor in ServerSync.shared?.syncSoon() }
        }
        listening = Task { [events, weak self] in
            for await message in events.messages() {
                switch message {
                case .connected, .event(.changed):
                    await self?.sync()
                case .event(.unknown):
                    break
                }
            }
        }
        polling = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.pollInterval)
                await self?.sync()
            }
        }
        Task { await sync() }
    }

    /// Pushes local changes a second after the last one (if anything is waiting). Changes
    /// pulled from the server also land here, but leave nothing to push.
    func syncSoon() {
        soon?.cancel()
        soon = Task { [weak self, engine] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            let pending = (try? await engine.pendingCount()) ?? 0
            self?.pending = pending
            if pending > 0 { await self?.sync() }
        }
    }

    /// Syncs now, recording the outcome for the status line.
    func sync() async {
        running += 1
        isSyncing = true
        defer {
            running -= 1
            isSyncing = running > 0
        }
        do {
            try await engine.sync()
            lastSynced = .now
            lastError = nil
        } catch {
            lastError = Self.describe(error)
        }
        pending = (try? await engine.pendingCount()) ?? pending
    }

    static func describe(_ error: any Error) -> String {
        switch error {
        case SyncTransportError.unauthorized:
            String(localized: "Token refused — check Settings")
        case SyncTransportError.server(_, let reason):
            reason
        default:
            error.localizedDescription
        }
    }
}
