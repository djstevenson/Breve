import BreveCore
import SQLiteData
import SwiftUI

/// The inspector on the right: the selected note's tags and where it lives, or the tags of
/// several selected notes.
struct NoteInspector: View {
    let notes: Set<NoteRef>
    /// Changes when the tag field should take focus (Note › Add Tag…).
    var tagFocusRequest: Int
    /// The revision showing in the note pane, chosen from the History section.
    @Binding var viewedRevision: RevisionSummary?

    var body: some View {
        if notes.count == 1, let note = notes.first {
            NoteInspectorContent(note: note, tagFocusRequest: tagFocusRequest, viewedRevision: $viewedRevision)
                // Rebuild the observed queries for each note.
                .id(note)
        } else if notes.count > 1 {
            MultipleNotesInspectorContent(notes: notes, tagFocusRequest: tagFocusRequest)
                .id(notes)
        } else {
            ContentUnavailableView("No Note Selected", systemImage: "doc.text")
        }
    }
}

private struct NoteInspectorContent: View {
    let note: NoteRef
    var tagFocusRequest: Int
    @Binding var viewedRevision: RevisionSummary?

    @FetchAll private var rows: [Note]
    @FetchAll private var folders: [Folder]
    @FetchAll private var tags: [String]
    @FetchAll private var syncedTagNames: [String]
    @FetchAll private var localTagNames: [String]
    @FetchAll private var revisions: [RevisionSummary]
    @Dependency(\.breveDatabases) private var databases
    @State private var showsAllRevisions = false

    /// How many revisions History lists before "Show All".
    private static let revisionLimit = 50

    init(note: NoteRef, tagFocusRequest: Int, viewedRevision: Binding<RevisionSummary?>) {
        @Dependency(\.breveDatabases) var databases
        self.note = note
        self.tagFocusRequest = tagFocusRequest
        _viewedRevision = viewedRevision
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
        _revisions = FetchAll(RevisionSummary.history(of: id), database: database)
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
            Section("History") {
                if revisions.isEmpty {
                    Text("Versions are saved as you edit, after a pause or when you switch notes. Save Version (⌘S) saves one now.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    let shown = showsAllRevisions ? revisions : Array(revisions.prefix(Self.revisionLimit))
                    ForEach(shown) { revision in
                        RevisionRow(revision: revision, isViewed: viewedRevision?.id == revision.id) {
                            viewedRevision = viewedRevision?.id == revision.id ? nil : revision
                        }
                    }
                    if shown.count < revisions.count {
                        Button("Show All \(revisions.count)") { showsAllRevisions = true }
                            .buttonStyle(.link)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    /// The note's tags, one per name (ignoring case), sorted.
    private var noteTags: [String] { uniqueTagNames(tags) }

    /// Tag names from both stores, for autocomplete.
    private var allTagNames: [String] { uniqueTagNames(syncedTagNames + localTagNames) }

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

/// A saved version: when, and on which Mac. Clicking it shows it in the note pane.
private struct RevisionRow: View {
    let revision: RevisionSummary
    let isViewed: Bool
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text(revision.createdAt, format: .dateTime.weekday(.abbreviated).day().month().year().hour().minute())
                    if !revision.deviceName.isEmpty {
                        Text(revision.deviceName)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 4)
                if isViewed {
                    Image(systemName: "eye")
                        .foregroundStyle(.tint)
                        .accessibilityLabel("Showing")
                }
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(isViewed ? "Click to return to the current text" : "Click to view this version")
    }
}

/// The tags of several selected notes. Tags every note has are tokens, so adding or removing
/// a token changes all of them; tags only some have are listed with buttons to add them to the
/// rest or remove them from all.
private struct MultipleNotesInspectorContent: View {
    let notes: Set<NoteRef>
    var tagFocusRequest: Int

    @FetchAll private var syncedUses: [TagUse]
    @FetchAll private var localUses: [TagUse]
    @FetchAll private var syncedTagNames: [String]
    @FetchAll private var localTagNames: [String]
    @Dependency(\.breveDatabases) private var databases

    init(notes: Set<NoteRef>, tagFocusRequest: Int) {
        @Dependency(\.breveDatabases) var databases
        self.notes = notes
        self.tagFocusRequest = tagFocusRequest
        let syncedIDs = notes.filter { $0.store == .iCloud }.map(\.id)
        let localIDs = notes.filter { $0.store == .local }.map(\.id)
        _syncedUses = FetchAll(
            TagUse.untrashed.where { _, _, note in note.id.in(syncedIDs) },
            database: databases.synced
        )
        _localUses = FetchAll(
            TagUse.untrashed.where { _, _, note in note.id.in(localIDs) },
            database: databases.local
        )
        _syncedTagNames = FetchAll(Tag.select(\.name), database: databases.synced)
        _localTagNames = FetchAll(Tag.select(\.name), database: databases.local)
    }

    var body: some View {
        let tags = selectionTags
        let common = tags.filter { $0.notes.count >= notes.count }
        let partial = tags.filter { $0.notes.count < notes.count }
        Form {
            Section("Tags on All Notes") {
                TagTokenField(
                    tags: common.map(\.name),
                    suggestions: uniqueTagNames(syncedTagNames + localTagNames),
                    focusRequest: tagFocusRequest,
                    onAdd: { name in apply { id, db in try Note.addTag(named: name, to: id, db: db) } },
                    onRemove: { name in apply { id, db in try Note.removeTag(named: name, from: id, db: db) } }
                )
                Text("Tags you add here go on all \(notes.count) notes.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if !partial.isEmpty {
                Section("Tags on Some Notes") {
                    ForEach(partial) { tag in
                        PartialTagRow(
                            tag: tag,
                            total: notes.count,
                            addToAll: { apply { id, db in try Note.addTag(named: tag.name, to: id, db: db) } },
                            removeFromAll: { apply { id, db in try Note.removeTag(named: tag.name, from: id, db: db) } }
                        )
                    }
                }
            }
            Section("Info") {
                LabeledContent("Selected") {
                    Text("^[\(notes.count) note](inflect: true)")
                }
            }
        }
        .formStyle(.grouped)
    }

    /// The selected notes' tags, merged by name across stores, each with the notes that have it.
    private var selectionTags: [MergedTag] {
        Tags.merge(names: [], uses: syncedUses.map { (.iCloud, $0) } + localUses.map { (.local, $0) })
    }

    /// Runs `change` for every selected note, in one write per store.
    private func apply(_ change: @escaping @Sendable (Note.ID, Database) throws -> Void) {
        withErrorReporting {
            for store in StoreKind.allCases {
                let ids = notes.filter { $0.store == store }.map(\.id)
                guard !ids.isEmpty else { continue }
                try databases[store].write { db in
                    for id in ids { try change(id, db) }
                }
            }
        }
    }
}

/// A tag only some of the selected notes have: "travel  2 of 5  ⊕ ⊖".
private struct PartialTagRow: View {
    let tag: MergedTag
    let total: Int
    var addToAll: () -> Void
    var removeFromAll: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Text(tag.name)
                .lineLimit(1)
            Spacer(minLength: 4)
            Text("\(tag.notes.count) of \(total)")
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.secondary)
            Button("Add to All Notes", systemImage: "plus.circle", action: addToAll)
                .help("Add “\(tag.name)” to all selected notes")
            Button("Remove from All Notes", systemImage: "minus.circle", action: removeFromAll)
                .help("Remove “\(tag.name)” from all selected notes")
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
    }
}

/// Names without case-insensitive duplicates, sorted.
private func uniqueTagNames(_ names: [String]) -> [String] {
    var seen: Set<String> = []
    return names
        .filter { seen.insert($0.lowercased()).inserted }
        .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
}

#Preview(traits: .dependencies { try $0.bootstrapDatabase() }) {
    @Previewable @State var note: NoteRef?
    NoteInspector(notes: note.map { [$0] } ?? [], tagFocusRequest: 0, viewedRevision: .constant(nil))
        .frame(width: 280, height: 400)
        .task {
            @Dependency(\.breveDatabases) var databases
            note = try? databases.synced.write { db in
                let folder = try Folder.create(named: "Recipes", in: nil, db: db)
                let created = try Note.create(in: folder.id, body: "# Pancakes", db: db)
                try Note.addTag(named: "breakfast", to: created.id, db: db)
                try Note.addTag(named: "family favourites", to: created.id, db: db)
                try NoteRevision.recordIfChanged(noteID: created.id, deviceName: "MacBook Pro", now: Date() - 86_400, db: db)
                try Note.updateBody(created.id, to: "# Pancakes\n\nServes 4", db: db)
                try NoteRevision.recordIfChanged(noteID: created.id, deviceName: "Mac Studio", db: db)
                return NoteRef(store: .iCloud, id: created.id)
            }
        }
}
