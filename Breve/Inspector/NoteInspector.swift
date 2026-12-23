import BreveCore
import SQLiteData
import SwiftUI

/// The inspector on the right: the selected note's tags and where it lives.
struct NoteInspector: View {
    let note: NoteRef?
    /// Changes when the tag field should take focus (Note › Add Tag…).
    var tagFocusRequest: Int

    var body: some View {
        if let note {
            NoteInspectorContent(note: note, tagFocusRequest: tagFocusRequest)
                // Rebuild the observed queries for each note.
                .id(note)
        } else {
            ContentUnavailableView("No Note Selected", systemImage: "doc.text")
        }
    }
}

private struct NoteInspectorContent: View {
    let note: NoteRef
    var tagFocusRequest: Int

    @FetchAll private var rows: [Note]
    @FetchAll private var folders: [Folder]
    @FetchAll private var tags: [String]
    @FetchAll private var syncedTagNames: [String]
    @FetchAll private var localTagNames: [String]
    @Dependency(\.breveDatabases) private var databases

    init(note: NoteRef, tagFocusRequest: Int) {
        @Dependency(\.breveDatabases) var databases
        self.note = note
        self.tagFocusRequest = tagFocusRequest
        let database = databases[note.store]
        let id = note.id
        _rows = FetchAll(Note.where { $0.id.eq(id) }, database: database)
        _folders = FetchAll(Folder.all, database: database)
        _tags = FetchAll(
            NoteTag.where { $0.noteID.eq(id) }.join(Tag.all) { $0.tagID.eq($1.id) }.select { $1.name },
            database: database
        )
        _syncedTagNames = FetchAll(Tag.select(\.name), database: databases.synced)
        _localTagNames = FetchAll(Tag.select(\.name), database: databases.local)
    }

    var body: some View {
        Form {
            Section("Tags") {
                TagTokenField(
                    tags: noteTags,
                    suggestions: allTagNames,
                    focusRequest: tagFocusRequest,
                    onAdd: { name in write { db in try Note.addTag(named: name, to: note.id, db: db) } },
                    onRemove: { name in write { db in try Note.removeTag(named: name, from: note.id, db: db) } }
                )
                Text("Tags label notes across folders. Type a name and press Return.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let row = rows.first {
                Section("Info") {
                    LabeledContent("Location", value: location(of: row))
                    LabeledContent("Created") {
                        Text(row.createdAt, format: .dateTime.day().month().year().hour().minute())
                    }
                    LabeledContent("Modified") {
                        Text(row.modifiedAt, format: .dateTime.day().month().year().hour().minute())
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    /// The note's tags, one per name (ignoring case), sorted.
    private var noteTags: [String] {
        var seen: Set<String> = []
        return tags
            .filter { seen.insert($0.lowercased()).inserted }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// Tag names from both stores, for autocomplete.
    private var allTagNames: [String] {
        var seen: Set<String> = []
        return (syncedTagNames + localTagNames)
            .filter { seen.insert($0.lowercased()).inserted }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// "iCloud › Recipes › Baking".
    private func location(of row: Note) -> String {
        let byID = Dictionary(folders.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var names: [String] = []
        var current = row.folderID
        var visited: Set<Folder.ID> = []
        while let id = current, let folder = byID[id], visited.insert(id).inserted {
            names.insert(folder.name, at: 0)
            current = folder.parentID
        }
        return ([String(localized: note.store.title)] + names).joined(separator: " › ")
    }

    private func write(_ change: @escaping @Sendable (Database) throws -> Void) {
        withErrorReporting {
            try databases[note.store].write { db in try change(db) }
        }
    }
}

#Preview(traits: .dependencies { try $0.bootstrapDatabase() }) {
    @Previewable @State var note: NoteRef?
    NoteInspector(note: note, tagFocusRequest: 0)
        .frame(width: 280, height: 400)
        .task {
            @Dependency(\.breveDatabases) var databases
            note = try? databases.synced.write { db in
                let folder = try Folder.create(named: "Recipes", in: nil, db: db)
                let created = try Note.create(in: folder.id, body: "# Pancakes", db: db)
                try Note.addTag(named: "breakfast", to: created.id, db: db)
                try Note.addTag(named: "family favourites", to: created.id, db: db)
                return NoteRef(store: .iCloud, id: created.id)
            }
        }
}
