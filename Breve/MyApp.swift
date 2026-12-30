import AppKit
import BreveCore
import SwiftUI

@main struct MyApp: App {
    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate

    init() {
        prepareDependencies {
            // If the databases can't be opened there's nothing useful the app can do.
            try! $0.bootstrapDatabase(syncMode: AppSync.mode)
        }
        // Before any window exists: the sidebar's status line reads `ServerSync.shared`,
        // which SwiftUI doesn't observe.
        ServerSync.startIfNeeded()
    }

    var body: some Scene {
        WindowGroup(id: "main") {
            ContentView()
        }
        .commands {
            BreveCommands()
            EditorModeCommands()
            InspectorCommands()
            TableCommands()
        }
        Settings {
            SettingsView()
        }
    }
}

/// Keeps synced notes current while Breve is running: through iCloud, or the Breve server
/// (`ServerSync`), whichever Settings chose.
final class AppDelegate: NSObject, NSApplicationDelegate {
    @Dependency(\.breveSyncEngine) private var syncEngine

    func applicationDidFinishLaunching(_ notification: Notification) {
        // The sync engine learns of changes made on other Macs from CloudKit's silent push
        // notifications, which only arrive once the app has registered with APNs.
        guard syncEngine != nil else { return }
        NSApplication.shared.registerForRemoteNotifications()
        SyncSoon.watchForChanges()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        // Push notifications can be delayed, or blocked on some networks, so also catch up
        // whenever Breve comes to the front. Failures (e.g. offline) are retried by the
        // engine's own scheduling, so they aren't reported here. Then finish deleting any
        // folders that were waiting (this also runs at launch, which activates the app).
        let syncEngine = self.syncEngine
        polling?.cancel()
        polling = nil
        Task {
            try? await syncEngine?.fetchChanges()
            await ServerSync.shared?.sync()
            FolderPurge.purgeAll()
        }
    }

    /// Fetches iCloud changes now and then while Breve is in the background.
    private var polling: Task<Void, Never>?

    func applicationDidResignActive(_ notification: Notification) {
        // In the background, CloudKit's pushes (low priority) can arrive minutes late, so a
        // window left open on another Mac would lag behind. Fetching is cheap when nothing
        // has changed.
        guard let syncEngine else { return }
        polling?.cancel()
        polling = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard !Task.isCancelled else { return }
                try? await syncEngine.fetchChanges()
            }
        }
    }

    func application(_ application: NSApplication, didReceiveRemoteNotification userInfo: [String: Any]) {
        // A change was made on another Mac. The sync engine would schedule a fetch itself, but
        // not necessarily straight away; fetch now so it shows up in seconds.
        guard let syncEngine else { return }
        Task { try? await syncEngine.fetchChanges() }
    }
}

/// Uploads iCloud changes promptly. The sync engine schedules uploads itself, sometimes a minute
/// or so after a change; this asks it to send a second after the last change.
@MainActor
enum SyncSoon {
    private static var task: Task<Void, Never>?
    /// Keeps the observation of the synced database alive.
    private static var observer: AnyObject?

    /// Sends soon after any change to the synced tables: edits, renames, moves, tags, trash…
    /// Changes the sync engine itself writes (fetched from iCloud) also trigger this; sending
    /// with nothing to send costs nothing.
    static func watchForChanges() {
        @Dependency(\.breveDatabases) var databases
        observer = BreveSync.observeChanges(in: databases.synced) {
            Task { @MainActor in send() }
        }
    }

    /// Sends pending changes after a short pause. Calls in quick succession send once.
    static func send() {
        @Dependency(\.breveSyncEngine) var syncEngine
        guard let syncEngine else { return }
        task?.cancel()
        // Detached: a task that inherited a CloudKit delegate callback's context would crash
        // CKSyncEngine ("Cannot await a call into CKSyncEngine from within a delegate callback").
        task = Task.detached {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            // Failures (e.g. offline) are retried by the engine's own scheduling.
            try? await syncEngine.sendChanges()
        }
    }
}

/// Finishes deleting folders (`Folder.purgePendingDeletions`). Deleting a folder only marks it,
/// with its notes trashed: iCloud refuses to delete a folder while a note there still refers to
/// it, so in iCloud the folder goes once the notes' changes have been sent.
@MainActor
enum FolderPurge {
    /// After folders were deleted or moved out of `store`.
    static func afterDeleting(in store: StoreKind) {
        @Dependency(\.breveSyncEngine) var syncEngine
        guard store == .iCloud, let syncEngine else {
            purge(store)
            return
        }
        Task {
            // If this fails (e.g. offline), the folders stay hidden and go at a later purge.
            try? await syncEngine.sendChanges()
            if purge(.iCloud) { SyncSoon.send() }
        }
    }

    /// Both stores: at launch and whenever Breve comes to the front. Also deletes notes that
    /// have been in the trash for 30 days.
    static func purgeAll() {
        let changedICloud = [purge(.iCloud), purgeExpiredTrash(.iCloud)].contains(true)
        purge(.local)
        purgeExpiredTrash(.local)
        if changedICloud { SyncSoon.send() }
    }

    /// Returns whether anything was deleted.
    @discardableResult
    private static func purgeExpiredTrash(_ store: StoreKind) -> Bool {
        @Dependency(\.breveDatabases) var databases
        let deleted = withErrorReporting {
            try databases[store].write { db in try Note.purgeExpiredTrash(db: db) }
        }
        return (deleted ?? 0) > 0
    }

    /// Returns whether anything changed.
    @discardableResult
    private static func purge(_ store: StoreKind) -> Bool {
        @Dependency(\.breveDatabases) var databases
        let result = withErrorReporting {
            try databases[store].write { db in try Folder.purgePendingDeletions(db: db) }
        }
        return (result?.deleted ?? 0) + (result?.waiting ?? 0) > 0
    }
}

/// File menu commands that act on the frontmost window.
struct BreveCommands: Commands {
    @FocusedValue(\.windowModel) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Note") { model?.newNote() }
                .keyboardShortcut("n")
                .disabled(model == nil)
            Button("New Folder") { model?.newFolder() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(model == nil)
            Divider()
            Button("New Window") { openWindow(id: "main") }
                .keyboardShortcut("n", modifiers: [.command, .option])
            Divider()
            Button("Quick Open…") { model?.showQuickOpen() }
                .keyboardShortcut("p")
                .disabled(model == nil)
            Button(MenuCommands.paletteTitle) { model?.showCommandPalette() }
                .keyboardShortcut("p", modifiers: [.command, .shift])
                .disabled(model == nil)
        }
        // Breve doesn't print; ⌘P is Quick Open.
        CommandGroup(replacing: .printItem) {}
        CommandGroup(replacing: .importExport) {
            Button("Import from Apple Notes…") { model?.showImportFromNotes() }
                .disabled(model == nil)
            Button("Restore Images and Files from Apple Notes…") { model?.showRestoreImagesFromNotes() }
                .disabled(model == nil)
            Divider()
            Button("Export All Notes…") { model?.exportAllNotes() }
                .disabled(model == nil || model?.exportProgress != nil)
            Button("Export Selection…") { model?.exportSelection() }
                .disabled(model?.canExportSelection != true || model?.exportProgress != nil)
            Button("Back Up Now…") { model?.backUpNow() }
                .disabled(model == nil || model?.exportProgress != nil)
            Divider()
            Button("Sync Now") {
                Task {
                    if let server = ServerSync.shared {
                        // Errors show in the sidebar's sync status.
                        await server.sync()
                        return
                    }
                    @Dependency(\.breveSyncEngine) var syncEngine
                    await withErrorReporting { try await syncEngine?.syncChanges() }
                }
            }
            .disabled(AppSync.mode == .off)
            .keyboardShortcut("r", modifiers: [.command, .option])
        }
        CommandGroup(after: .textEditing) {
            Button("Find in Notes…") { model?.showSearch() }
                .keyboardShortcut("f", modifiers: [.command, .shift])
                .disabled(model == nil)
        }
    }
}

/// View menu: switch between Edit, Split and Preview in the frontmost window.
struct EditorModeCommands: Commands {
    @FocusedValue(\.editorMode) private var mode

    var body: some Commands {
        CommandGroup(before: .sidebar) {
            ForEach(EditorMode.allCases) { option in
                Button {
                    mode?.wrappedValue = option
                } label: {
                    Text(option.title)
                }
                .keyboardShortcut(option.shortcut, modifiers: [.command, .option])
                .disabled(mode == nil)
            }
            Divider()
        }
    }
}

/// View › Show/Hide Inspector, and the Note menu's Add Tag….
struct InspectorCommands: Commands {
    @FocusedValue(\.inspectorVisible) private var inspectorVisible
    @FocusedValue(\.windowModel) private var model
    @FocusedValue(\.noteEditor) private var editor

    var body: some Commands {
        CommandGroup(after: .sidebar) {
            Button(inspectorVisible?.wrappedValue == true ? "Hide Inspector" : "Show Inspector") {
                inspectorVisible?.wrappedValue.toggle()
            }
            .keyboardShortcut("0", modifiers: [.command, .option])
            .disabled(inspectorVisible == nil)
        }
        CommandMenu("Note") {
            Button("Add Tag…") { model?.requestAddTag() }
                .keyboardShortcut("t", modifiers: [.command, .control])
                .disabled(model?.selectedNotes.isEmpty ?? true)
            Button("Attach File…") { editor?.chooseFilesToAttach() }
                .keyboardShortcut("a", modifiers: [.command, .shift])
                .disabled(editor?.note == nil || editor?.isReadOnly != false)
            Divider()
            Button("Save Version") { editor?.saveVersion() }
                .keyboardShortcut("s")
                .disabled(editor?.note == nil || editor?.isReadOnly != false)
        }
    }
}

/// The Table menu: editing the Markdown table at the caret. In the editor, Tab and ⇧Tab move
/// between cells, Return adds a row, ⇧Return breaks a line within a cell, and ⌥↑/⌥↓ move rows.
/// (Those keys aren't on the menu items: the editor handles them, and outside a table they keep
/// their usual meaning.)
struct TableCommands: Commands {
    @FocusedValue(\.noteEditor) private var editor

    var body: some Commands {
        CommandMenu("Table") {
            Button("Insert Table") { editor?.tableCommand(.insertTable) }
                .disabled(!(editor?.canInsertTable ?? false))
            Button("Format Table") { editor?.tableCommand(.format) }
                .disabled(!canEdit)
            Divider()
            Button("Insert Row Above") { editor?.tableCommand(.insertRowAbove) }
                .disabled(!canEdit)
            Button("Insert Row Below") { editor?.tableCommand(.insertRowBelow) }
                .disabled(!canEdit)
            Button("Insert Column Left") { editor?.tableCommand(.insertColumnLeft) }
                .disabled(!canEdit)
            Button("Insert Column Right") { editor?.tableCommand(.insertColumnRight) }
                .disabled(!canEdit)
            Divider()
            Button("Delete Row") { editor?.tableCommand(.deleteRow) }
                .disabled(!canEdit)
            Button("Delete Column") { editor?.tableCommand(.deleteColumn) }
                .disabled(!canEdit)
            Divider()
            Button("Move Row Up") { editor?.tableCommand(.moveRowUp) }
                .disabled(!canEdit)
            Button("Move Row Down") { editor?.tableCommand(.moveRowDown) }
                .disabled(!canEdit)
            Button("Move Column Left") { editor?.tableCommand(.moveColumnLeft) }
                .disabled(!canEdit)
            Button("Move Column Right") { editor?.tableCommand(.moveColumnRight) }
                .disabled(!canEdit)
            Divider()
            Menu("Align Column") {
                Button("Left") { editor?.tableCommand(.alignLeft) }
                Button("Centre") { editor?.tableCommand(.alignCenter) }
                Button("Right") { editor?.tableCommand(.alignRight) }
                Button("Default") { editor?.tableCommand(.alignNone) }
            }
            .disabled(!canEdit)
            Divider()
            Button("Copy as CSV") { editor?.copyTableAsCSV() }
                .disabled(!canEdit)
            Button("Export as CSV…") { editor?.exportTableAsCSV() }
                .disabled(!canEdit)
        }
    }

    private var canEdit: Bool { editor?.canEditTable ?? false }
}
