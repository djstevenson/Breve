import BreveCore
import SQLiteData
import SwiftUI

/// The Tags mode of the sidebar: every tag (merged across both stores by name, ignoring case),
/// each expanding to show its notes.
struct TagsSidebar: View {
    @Bindable var model: WindowModel

    @FetchAll private var syncedUses: [TagUse]
    @FetchAll private var localUses: [TagUse]
    @FetchAll private var syncedTagNames: [String]
    @FetchAll private var localTagNames: [String]

    /// Selected note rows. A note can appear under several tags, so rows are identified by
    /// tag and note; the window's selection is the set of notes.
    @State private var selectedRows: Set<TagNoteRow> = []
    @State private var renaming: TagRename?
    @State private var deleting: MergedTag?

    init(model: WindowModel) {
        @Dependency(\.breveDatabases) var databases
        self.model = model
        _syncedUses = FetchAll(TagUse.untrashed, database: databases.synced)
        _localUses = FetchAll(TagUse.untrashed, database: databases.local)
        _syncedTagNames = FetchAll(Tag.select(\.name), database: databases.synced)
        _localTagNames = FetchAll(Tag.select(\.name), database: databases.local)
    }

    var body: some View {
        let tags = mergedTags
        Group {
            if tags.isEmpty {
                SidebarEmptyState(
                    "No Tags",
                    systemImage: "tag",
                    description: "Select a note and add tags in the inspector (⌥⌘0)."
                )
            } else {
                List(selection: $selectedRows) {
                    ForEach(tags) { tag in
                        DisclosureGroup(isExpanded: expansion(of: tag)) {
                            ForEach(tag.notes) { note in
                                TagNoteRowView(note: note)
                                    .tag(TagNoteRow(tag: tag.id, note: note.id))
                                    .contextMenu { noteMenu(for: note, in: tag) }
                            }
                        } label: {
                            TagRowView(tag: tag)
                                .contextMenu { tagMenu(for: tag) }
                        }
                    }
                }
                .listStyle(.sidebar)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onChange(of: selectedRows) { _, rows in
            let items = Set(rows.map { SidebarItem(store: $0.note.store, node: .note($0.note.noteID)) })
            if model.selectedItems != items {
                model.selectedItems = items
            }
        }
        .onChange(of: model.selectedItems) { _, items in
            // Drop rows for notes that are no longer selected (e.g. trashed, or chosen elsewhere).
            let kept = selectedRows.filter { items.contains(SidebarItem(store: $0.note.store, node: .note($0.note.noteID))) }
            if kept != selectedRows { selectedRows = kept }
        }
        .alert("Rename Tag", isPresented: isPresented($renaming), presenting: renaming) { rename in
            TextField("Name", text: Binding(
                get: { renaming?.newName ?? rename.newName },
                set: { renaming?.newName = $0 }
            ))
            Button("Rename") {
                if let renaming { model.renameTag(renaming.tag.name, to: renaming.newName) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { rename in
            Text("Renaming to the name of another tag merges the two.")
        }
        .confirmationDialog(
            "Delete the tag “\(deleting?.name ?? "")”?",
            isPresented: isPresented($deleting),
            presenting: deleting
        ) { tag in
            Button("Delete Tag", role: .destructive) { model.deleteTag(tag.name) }
        } message: { tag in
            Text("^[\(tag.notes.count) note](inflect: true) will lose this tag. The notes aren't deleted.")
        }
    }

    /// Tags from both stores, merged by name.
    private var mergedTags: [MergedTag] {
        Tags.merge(
            names: syncedTagNames + localTagNames,
            uses: syncedUses.map { (.iCloud, $0) } + localUses.map { (.local, $0) }
        )
    }

    private func expansion(of tag: MergedTag) -> Binding<Bool> {
        Binding(
            get: { model.expandedTags.contains(tag.id) },
            set: { isExpanded in
                if isExpanded { model.expandedTags.insert(tag.id) } else { model.expandedTags.remove(tag.id) }
            }
        )
    }

    @ViewBuilder
    private func tagMenu(for tag: MergedTag) -> some View {
        Button("Rename…") { renaming = TagRename(tag: tag, newName: tag.name) }
        Button("Delete Tag…") { deleting = tag }
    }

    @ViewBuilder
    private func noteMenu(for note: MergedTag.Note, in tag: MergedTag) -> some View {
        let notes = notesForMenu(clicked: note)
        Button("Add Tag…") {
            model.selectedItems = Set(notes.map { SidebarItem(store: $0.store, node: .note($0.id)) })
            model.requestAddTag()
        }
        Button(notes.count > 1 ? "Remove “\(tag.name)” from \(notes.count) Notes" : "Remove “\(tag.name)”") {
            model.removeTag(tag.name, from: notes)
        }
    }

    /// The notes a note row's context menu acts on: the selection if the row is in it,
    /// otherwise just that note.
    private func notesForMenu(clicked note: MergedTag.Note) -> Set<NoteRef> {
        let clicked = NoteRef(store: note.store, id: note.summary.id)
        let selected = model.selectedNotes
        return selected.contains(clicked) ? selected : [clicked]
    }

    private func isPresented<T>(_ value: Binding<T?>) -> Binding<Bool> {
        Binding(get: { value.wrappedValue != nil }, set: { if !$0 { value.wrappedValue = nil } })
    }
}

/// A note row under a tag. The same note can be under several tags, so the tag is part of the ID.
private struct TagNoteRow: Hashable {
    var tag: MergedTag.ID
    var note: MergedTag.Note.ID
}

private struct TagRename {
    var tag: MergedTag
    var newName: String
}

/// A tag: its name and how many notes have it.
private struct TagRowView: View {
    let tag: MergedTag

    var body: some View {
        HStack(spacing: 6) {
            Label(tag.name, systemImage: "tag")
                .lineLimit(1)
            Spacer(minLength: 4)
            Text(tag.notes.count, format: .number)
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
    }
}

/// A note under a tag: which store it's in and its title.
private struct TagNoteRowView: View {
    let note: MergedTag.Note

    var body: some View {
        Label {
            if note.summary.title.isEmpty {
                Text("Untitled").foregroundStyle(.secondary)
            } else {
                Text(note.summary.title)
            }
        } icon: {
            Image(systemName: note.store.systemImage)
                .accessibilityLabel(Text(note.store.title))
        }
        .lineLimit(1)
    }
}

#Preview(traits: .dependencies { try $0.bootstrapDatabase() }) {
    @Previewable @State var model = WindowModel()
    TagsSidebar(model: model)
        .frame(width: 260, height: 400)
        .task {
            @Dependency(\.breveDatabases) var databases
            model.expandedTags = ["recipes"]
            try? databases.synced.write { db in
                let pancakes = try Note.create(in: nil, body: "# Pancakes", db: db)
                let soup = try Note.create(in: nil, body: "# Leek soup", db: db)
                try Note.addTag(named: "recipes", to: pancakes.id, db: db)
                try Note.addTag(named: "recipes", to: soup.id, db: db)
                try Note.addTag(named: "breakfast", to: pancakes.id, db: db)
            }
            try? databases.local.write { db in
                let note = try Note.create(in: nil, body: "# Team lunch ideas", db: db)
                try Note.addTag(named: "Recipes", to: note.id, db: db)
            }
        }
}
