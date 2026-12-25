import AppKit
import Foundation

/// The AppleScript that reads Apple Notes on Breve's behalf, and its installation.
///
/// A sandboxed app can read, but not write, its Application Scripts folder, so the user saves
/// the script there through a Save panel (which grants Breve permission to write that file).
nonisolated enum AppleNotesScript {
    /// Bump when `source` changes, so an older installed copy is replaced.
    static let version = 2
    static let fileName = "Breve Apple Notes Reader.applescript"

    // Apple Event codes for calling a script handler ('ascr' / 'psbr' / 'snam').
    static let subroutineEventClass = AEEventClass(0x6173_6372)
    static let subroutineEventID = AEEventID(0x7073_6272)
    static let subroutineNameKeyword = AEKeyword(0x736E_616D)

    /// Breve's Application Scripts folder (~/Library/Application Scripts/com.ytfc.Breve).
    static var scriptsDirectory: URL? {
        try? FileManager.default.url(
            for: .applicationScriptsDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
    }

    /// The installed script, if it exists.
    static var installedURL: URL? {
        guard let url = scriptsDirectory?.appending(path: fileName),
            FileManager.default.fileExists(atPath: url.path(percentEncoded: false))
        else { return nil }
        return url
    }

    /// Asks the user to save the script into the Application Scripts folder.
    /// Returns `true` once it's installed there.
    @MainActor
    static func install() async throws -> Bool {
        guard let directory = scriptsDirectory else { return false }
        let panel = NSSavePanel()
        panel.title = String(localized: "Install Apple Notes Reader")
        panel.message = String(
            localized: "To read your notes, Breve needs this script in its scripts folder. Click Save to install it. It only reads from Notes and never changes anything."
        )
        panel.prompt = String(localized: "Save")
        panel.directoryURL = directory
        panel.nameFieldStringValue = fileName
        panel.canCreateDirectories = false
        guard await panel.begin() == .OK, let url = panel.url else { return false }
        try Data(source.utf8).write(to: url, options: .atomic)
        return url.deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL
            && url.lastPathComponent == fileName
    }

    /// The script. Handlers take and return only lists, strings, numbers, dates and booleans.
    static let source = """
        -- Breve Apple Notes Reader (version \(version))
        -- Installed by Breve so it can import your notes. It only reads from Notes.

        on breveScriptVersion()
            return \(version)
        end breveScriptVersion

        -- {{folder id, name, parent folder id or "", note count, account name}, ...}
        on listFolders()
            tell application id "com.apple.Notes"
                set out to {}
                repeat with acc in accounts
                    set accName to name of acc
                    repeat with f in folders of acc
                        set c to container of f
                        if class of c is folder then
                            set pid to id of c
                        else
                            set pid to ""
                        end if
                        set end of out to {id of f, name of f, pid, count of notes of f, accName}
                    end repeat
                end repeat
                return out
            end tell
        end listFolders

        -- {ids, creation dates, modification dates, locked flags} for the notes in a folder
        on folderMetadata(folderID)
            tell application id "com.apple.Notes"
                set f to folder id folderID
                return {id of notes of f, creation date of notes of f, modification date of notes of f, password protected of notes of f}
            end tell
        end folderMetadata

        -- HTML bodies of notes firstIndex through lastIndex (1-based) of a folder
        on folderBodies(folderID, firstIndex, lastIndex)
            tell application id "com.apple.Notes"
                return body of notes firstIndex thru lastIndex of folder id folderID
            end tell
        end folderBodies

        on noteBody(noteID)
            tell application id "com.apple.Notes"
                return body of note id noteID
            end tell
        end noteBody

        -- {{note id, {attachment names ("" if none)}}, ...} for the notes in a folder that have attachments
        on folderAttachmentNames(folderID)
            tell application id "com.apple.Notes"
                set out to {}
                repeat with nt in notes of folder id folderID
                    try
                        set atts to attachments of nt
                        if (count of atts) > 0 then
                            set attachmentNames to {}
                            repeat with a in atts
                                set n to name of a
                                if n is missing value then set n to ""
                                set end of attachmentNames to (n as text)
                            end repeat
                            set end of out to {id of nt, attachmentNames}
                        end if
                    end try
                end repeat
                return out
            end tell
        end folderAttachmentNames

        -- The contents of a note's attachment (1-based). Notes saves it to a temporary folder,
        -- which is read and then deleted.
        on attachmentData(noteID, attachmentIndex)
            set tempFolder to do shell script "mktemp -d /tmp/breve.XXXXXX"
            set tempFile to tempFolder & "/attachment"
            try
                tell application id "com.apple.Notes"
                    save attachment attachmentIndex of note id noteID in POSIX file tempFile
                end tell
                set fileData to read (POSIX file tempFile) as data
            on error errorMessage number errorNumber
                do shell script "rm -rf " & quoted form of tempFolder
                error errorMessage number errorNumber
            end try
            do shell script "rm -rf " & quoted form of tempFolder
            return fileData
        end attachmentData
        """
}
