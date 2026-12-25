import AppKit
import Foundation

/// A folder in Apple Notes.
nonisolated struct NotesFolderInfo: Identifiable, Hashable, Sendable {
    /// Notes' own ID (an `x-coredata://` URL string).
    let id: String
    let name: String
    /// The containing folder, or `nil` for a folder at the top of its account.
    let parentID: String?
    /// Notes directly in this folder (not in subfolders).
    let noteCount: Int
    let accountName: String
}

/// A note read from Apple Notes, still as HTML.
nonisolated struct NotesNoteData: Sendable {
    let id: String
    let html: String
    let createdAt: Date
    let modifiedAt: Date
}

/// What was read from one folder.
nonisolated struct NotesFolderContents: Sendable {
    var notes: [NotesNoteData] = []
    /// Locked notes can't be read over AppleScript and are skipped.
    var lockedCount = 0
    /// Notes that couldn't be read for another reason.
    var failedCount = 0
}

nonisolated enum AppleNotesError: LocalizedError {
    /// Breve's reader script isn't in its Application Scripts folder, or is out of date.
    case scriptNotInstalled
    /// The user hasn't allowed Breve to control Notes (System Settings › Privacy & Security ›
    /// Automation).
    case notAuthorized
    case scriptFailed(number: Int, message: String)

    var errorDescription: String? {
        switch self {
        case .scriptNotInstalled:
            String(localized: "Breve's Apple Notes script needs to be installed first.")
        case .notAuthorized:
            String(localized: "Breve isn't allowed to read from Notes. Turn on Notes for Breve in System Settings › Privacy & Security › Automation, then try again.")
        case .scriptFailed(let number, let message):
            String(localized: "Notes reported an error (\(number)): \(message)")
        }
    }
}

/// Reads folders and notes from Apple Notes. Nothing in Notes is changed.
///
/// Breve is sandboxed, and Notes doesn't let sandboxed apps read notes over Apple Events.
/// So the reading is done by a small AppleScript (`AppleNotesScript.source`) that the user
/// saves once into Breve's Application Scripts folder; macOS runs scripts there outside the
/// sandbox (`NSUserAppleScriptTask`). This type calls that script's handlers.
///
/// An actor, so calls run one at a time and off the main thread.
actor AppleNotesReader {
    /// How many bodies to fetch per call. Larger batches are faster, but a batch fails as a
    /// whole if it contains a locked note (and is then re-read one note at a time).
    private static let batchSize = 25

    /// The version of the installed script, or `nil` if it isn't installed (or can't run).
    func installedScriptVersion() async -> Int? {
        guard let result = try? await call("brevescriptversion") else { return nil }
        return Int(result.int32Value)
    }

    /// Every folder in every account.
    func folders() async throws -> [NotesFolderInfo] {
        let result = try await call("listfolders")
        return result.items.compactMap { row in
            let fields = row.items
            guard fields.count == 5, let id = fields[0].stringValue else { return nil }
            let parent = fields[2].stringValue ?? ""
            return NotesFolderInfo(
                id: id,
                name: fields[1].stringValue ?? "",
                parentID: parent.isEmpty ? nil : parent,
                noteCount: Int(fields[3].int32Value),
                accountName: fields[4].stringValue ?? ""
            )
        }
    }

    /// Reads the notes directly in a folder.
    ///
    /// - Parameter progress: Called with the number of notes read so far.
    func contents(
        ofFolder folderID: String,
        progress: @Sendable (Int) -> Void = { _ in }
    ) async throws -> NotesFolderContents {
        let metadata = try await call("foldermetadata", .init(string: folderID)).items
        guard metadata.count == 4 else { return NotesFolderContents() }
        let ids = metadata[0].items.map { $0.stringValue ?? "" }
        let created = metadata[1].items.map { $0.dateValue ?? .distantPast }
        let modified = metadata[2].items.map { $0.dateValue ?? .distantPast }
        let locked = metadata[3].items.map(\.booleanValue)
        guard [created.count, modified.count, locked.count].allSatisfy({ $0 == ids.count }) else {
            throw AppleNotesError.scriptFailed(number: 0, message: "Notes returned inconsistent lists")
        }

        var contents = NotesFolderContents()
        var start = 0
        while start < ids.count {
            try Task.checkCancellation()
            let end = min(start + Self.batchSize, ids.count)
            let batch = start..<end
            var bodies: [String?] = batch.map { _ in nil }
            // A locked note fails the whole range, so such batches are read note by note.
            if !batch.contains(where: { locked[$0] }) {
                // AppleScript ranges are 1-based and inclusive.
                let fetched = try? await call(
                    "folderbodies",
                    .init(string: folderID),
                    .init(int32: Int32(start + 1)),
                    .init(int32: Int32(end))
                ).items.map(\.stringValue)
                if let fetched, fetched.count == batch.count { bodies = fetched }
            }
            for (offset, index) in batch.enumerated() {
                if locked[index] {
                    contents.lockedCount += 1
                    continue
                }
                var html = bodies[offset]
                if html == nil {
                    html = try? await call("notebody", .init(string: ids[index])).stringValue
                }
                guard let html else {
                    contents.failedCount += 1
                    continue
                }
                contents.notes.append(
                    NotesNoteData(id: ids[index], html: html, createdAt: created[index], modifiedAt: modified[index])
                )
            }
            start = end
            progress(start)
        }
        return contents
    }

    /// Names of the attachments of each note in a folder that has any, by note ID. An
    /// attachment without a name (e.g. a link preview) has "".
    func attachmentNames(inFolder folderID: String) async throws -> [String: [String]] {
        let result = try await call("folderattachmentnames", .init(string: folderID))
        var names: [String: [String]] = [:]
        for row in result.items {
            let fields = row.items
            guard fields.count == 2, let id = fields[0].stringValue else { continue }
            names[id] = fields[1].items.map { $0.stringValue ?? "" }
        }
        return names
    }

    /// The contents of a note's attachment, by its position in `attachmentNames` (0-based).
    func attachmentData(noteID: String, index: Int) async throws -> Data {
        try await call("attachmentdata", .init(string: noteID), .init(int32: Int32(index + 1))).data
    }

    // MARK: Calling the script

    /// Calls a handler in the installed script. Handler names are lowercase, as AppleScript
    /// stores them.
    private func call(_ handler: String, _ arguments: NSAppleEventDescriptor...) async throws -> NSAppleEventDescriptor {
        guard let url = AppleNotesScript.installedURL,
            let task = try? NSUserAppleScriptTask(url: url)
        else { throw AppleNotesError.scriptNotInstalled }

        let event = NSAppleEventDescriptor.appleEvent(
            withEventClass: AppleNotesScript.subroutineEventClass,
            eventID: AppleNotesScript.subroutineEventID,
            targetDescriptor: .null(),
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        event.setParam(NSAppleEventDescriptor(string: handler), forKeyword: AppleNotesScript.subroutineNameKeyword)
        let list = NSAppleEventDescriptor.list()
        for (index, argument) in arguments.enumerated() {
            list.insert(argument, at: index + 1)
        }
        event.setParam(list, forKeyword: keyDirectObject)

        do {
            return try await task.execute(withAppleEvent: event)
        } catch let error as NSError {
            let number = error.userInfo[NSAppleScript.errorNumber] as? Int ?? error.code
            // -1743: the user denied (or dismissed) the request to control Notes.
            if number == -1743 { throw AppleNotesError.notAuthorized }
            let message = error.userInfo[NSAppleScript.errorMessage] as? String ?? error.localizedDescription
            throw AppleNotesError.scriptFailed(number: number, message: message)
        }
    }
}

extension NSAppleEventDescriptor {
    /// The items of a list descriptor (empty for anything else).
    nonisolated var items: [NSAppleEventDescriptor] {
        guard numberOfItems > 0 else { return [] }
        return (1...numberOfItems).compactMap { atIndex($0) }
    }
}
