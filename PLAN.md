# Breve plan

## Goals
- Markdown is the native format (GFM: tables, task lists, strikethrough)
- iCloud sync by default; chosen folders never leave the Mac they were created on
- Good editor (CodeMirror 6), optional live preview
- Folder hierarchy plus user-defined tags
- Search: plain text, exact substring, regex
- Images and attachments
- Mac first, then iOS and iPadOS
- Backup via Time Machine, not iCloud

## Storage model
- Two databases with the same schema:
  - `synced.sqlite`, synced with iCloud via SQLiteData's SyncEngine
  - `local.sqlite`, never synced
- The sidebar has two roots, "iCloud" and "On This Mac". A folder's sync
  setting comes from its root. A local folder can't sit inside a synced one.
- Moving a note or folder between roots deletes it from one database and
  inserts it in the other, with its revisions, tag links and attachments,
  in one operation. The UI warns that moving to local removes the note from
  other devices.
- Rows can't reference rows in the other database. Tags exist in each
  database and the UI merges them by name, ignoring case. Name-based merging
  also handles duplicate tags created offline on two Macs, since there are
  no UNIQUE constraints.
- Follow SyncEngine's schema rules from day one: UUID primary keys, no
  UNIQUE constraints, defaults on every NOT NULL column, and no table that
  references itself (SyncEngine refuses to start), so `folders.parentID`
  is a plain column rather than a foreign key.
- Conflicts: newest version wins. Revision history makes the losing version
  recoverable.

## Schema (BreveCore)

| Table | Columns |
| --- | --- |
| `folders` | id, parentID (nullable; not a foreign key), name |
| `notes` | id, folderID (nullable = top level; `ON DELETE SET NULL`), title (derived), body, createdAt, modifiedAt, isTrashed, trashedAt |
| `noteRevisions` | id, noteID, body, createdAt, deviceName |
| `tags` | id, name |
| `noteTags` | id, noteID, tagID |
| `attachments` | id, noteID, filename, uti, data (BLOB), createdAt |
| `noteTexts` | FTS5 (noteID UNINDEXED, title, body; unicode61, remove_diacritics), kept current by temporary triggers, never synced |
| `noteTrigrams` | FTS5 (noteID UNINDEXED, body; trigram, case-insensitive) for exact substring search, kept current by temporary triggers, never synced |
| `noteSearchKeys` | id (INTEGER PRIMARY KEY), noteID: each note's rowid in both FTS tables, so the triggers find its rows through an index (FTS5 can't index noteID); never synced |

- **Titles** come from the first non-blank line, minus any heading marker,
  emphasis wrapping the whole line (`**Title**`) and backslash escapes.
  `notes.title` is a cache that BreveCore rewrites on every save (so the
  tree doesn't load bodies); it's never edited directly.
- **Sorting:** folders by name, then notes by title (Finder-style ordering).
- **Trash:** trashing a note sets `isTrashed` and `trashedAt`. Trashing a
  folder trashes the notes inside (moving them to the top level) and marks
  the folder and its subfolders for deletion (see Sync: deleting folders is
  two steps). Trashed notes are deleted for good 30 days after `trashedAt`
  (or `modifiedAt`, for notes trashed before it was recorded), at launch and
  whenever Breve comes to the front. Put Back returns a note to its folder
  if that still exists, otherwise to the top level.
- **Missing parents:** a folder whose parent is gone (deleted on another
  Mac) shows at the top level, and a note whose folder is deleted moves to
  the top level rather than being deleted with it.
- **Backups:** before a migration runs on a database that has data, and
  before the first sync, a copy goes to `Breve/Backups/`, as does
  `synced.sqlite` before the sync engine deletes local data on an iCloud
  sign-out or account change. Only the newest 10 copies of each kind are
  kept (pruned at launch and after each copy). File › Back Up Now… copies
  both databases into a dated folder wherever you choose (the last folder
  is remembered); restoring is copying them back while Breve isn't running.
- **Export:** File › Export All Notes… writes a dated folder with `iCloud/`
  and `On This Mac/`, mirroring the folder tree; Export Selection… (and the
  sidebar's Export…) writes the selected notes and folders. One `.md` file
  per note, named from the title (numbered on clashes, ignoring case), file
  dates from created/modified, tags as YAML front matter. Attachments go in
  an `attachments/` folder beside the notes, with links rewritten to
  relative paths. Trashed notes aren't exported.
- **FTS rows** refer to notes by `noteID`, not rowid, because `VACUUM` can
  renumber rowids.
- **Tags** are metadata only. Text like `#word` in the body isn't parsed as a tag.
- **Revisions** are insert-only and synced. A new revision is saved per
  editing session (about 30 seconds idle, or when switching notes), not per
  keystroke, or on demand with Note › Save Version (⌘S). Restoring first
  records the current text, then records the restored text, so a restore can
  be undone. Pruning comes later because revisions use iCloud storage.
- **Attachments** are stored in their own table so note rows stay small. The
  Markdown refers to them as `![name](breve-attachment://<uuid>)` (images) or
  `[name](breve-attachment://<uuid>)` (other files). Links are looked up by
  ID in either store, so a copied link keeps working. The WKWebView serves
  them through a `WKURLSchemeHandler`. SQLiteData syncs `Data` columns as
  CloudKit assets.
- An attachment lives as long as its note. Removing its link keeps it, so
  Undo and old revisions still show it; cleaning up unlinked attachments
  comes later. Restore as New Note copies the attachments it links to.
- Images whose longer side is over 2,000 px are downscaled (JPEG at 0.85, or
  PNG with transparency; GIFs are kept); the status bar says so. Files over
  50 MB are refused.

## Editor
- CodeMirror 6, `@codemirror/lang-markdown` with GFM, bundled with esbuild
  into one JS file that ships as an app resource
- The sandboxed app needs the Outgoing Connections (Client) entitlement
  (`ENABLE_OUTGOING_NETWORK_CONNECTIONS`): without it WKWebView's content
  process is killed at launch, even for local pages.
- Editor JS posts every change (at most once per frame); Swift keeps the
  latest text and saves after 300 ms idle, so switching notes, closing or
  quitting saves synchronously.
- Swift ↔ JS bridge over `WKScriptMessageHandler` with JSON messages
  (`load`, `changed`, `selection`, `command`). Saves are debounced on the
  Swift side.
- Preview: rendered with markdown-it (GFM tables, task-list plugin, raw
  HTML disabled, single newlines kept as line breaks) in the same WKWebView;
  a side-by-side pane first; Obsidian-style inline preview using
  CM6 decorations maybe later
- Tables stay GFM pipe tables; the logic is in `EditorWeb/src/tables.js`
  (pure, tested with `npm test`), the CodeMirror side in `tableEditing.js`.
  - Editing: Tab/⇧Tab move between cells (Tab from the last cell adds a
    row), Return adds a row (on an empty last row it leaves the table),
    ⇧Return inserts `<br>` (a line break in the cell), ⌥↑/⌥↓ move rows
    below the header. A Table menu has insert/delete/move rows and columns,
    column alignment, Format Table, Insert Table, Copy as CSV and Export as
    CSV….
  - Columns re-align on Tab/Return, on table commands, and when the caret
    leaves a table you edited; untouched tables are never rewritten. Width
    counts CJK and emoji as 2. Table lines don't wrap in the editor.
  - Paste: tab-separated text (Numbers, Excel) or HTML with a `<table>`
    (Safari, Mail, Notes) becomes a table; ⌘Z gives the raw paste. Copying
    table rows adds an HTML table to the pasteboard, marked so Breve's own
    copies paste back as Markdown. CSV files (up to 2,000 rows / 1 MB)
    dropped, pasted or attached become tables.
  - Preview: `<br>` (only) renders as a line break; tables sit in a
    scrolling box with a sticky header and striped rows.
  - Apple Notes import joins a cell's lines with `<br>` and aligns columns.
- Attachments: paste, drag and drop, or Note › Attach File… (⇧⌘A) stores the
  file and inserts its link on its own line. Pasted text that comes with a
  picture of itself (Numbers, Word) pastes as text. Images show as
  thumbnails under their line in the editor and inline in Preview; files
  show as a 📎 chip. Double-click opens Quick Look.
- Revisions: `breve.showRevision` shows an old version read-only. With Show
  Changes, `@codemirror/merge`'s unified view shows the current text with
  changes since that version (red removed, green added, old → new); the
  preview always renders the old version.

## Search

| Mode | How |
| --- | --- |
| Words | FTS5 unicode61, prefix matching, bm25 ranking; one snippet per note |
| Exact | FTS5 trigram for queries of 3+ characters; full scan for shorter ones; every matching line |
| Regex | Full scan with `NSRegularExpression` (`^`/`$` per line), off the main thread, cancellable; every matching line |

Exact and Regex have a Match Case toggle, sort notes newest first, and list
up to 50 matching lines per note. Choosing a line opens the note and selects
the match in the editor. Searches query both databases and merge the results.

## Import from Apple Notes
- File › Import from Apple Notes…: choose Notes folders and a destination
  (iCloud or On This Mac); everything goes into a new top-level "Apple Notes"
  folder, keeping the folder hierarchy and each note's dates, with an initial
  revision. Nothing is written until every note is read and converted.
- The sandbox blocks Apple Events to Notes (its only scripting access group
  is for opening links), so a small AppleScript does the reading. The user
  saves it once, through a Save panel, into
  `~/Library/Application Scripts/com.ytfc.Breve`; Breve runs it with
  `NSUserAppleScriptTask`.
- Notes HTML (one `<div>` per line, nested `<ul>` inside `<ul>`, tables
  without header rows) is converted by our own converter
  (`EditorWeb/src/import.js`) in a hidden WKWebView. Tables become GFM
  tables with the first row as header. Locked notes are skipped. Inline
  `#tags` stay as text; no Breve tags are created.
- Images come inline in the HTML (`data:` URLs) and become attachments where
  they were. Other files aren't in the HTML: the script lists each note's
  attachments and has Notes save them, and they're linked at the end of the
  note. Notes doesn't expose every attachment: unnamed ones (link previews,
  scans) can't be saved, and some PDFs aren't listed at all.
- File › Restore Images and Files from Apple Notes… puts them back into notes
  imported before Breve kept them: matched by creation time (to the second)
  and title, in place for unedited notes, after their line or at the end for
  edited ones. Both databases are backed up first, revisions are recorded,
  and running it again adds nothing.
- Obsidian import was dropped: nothing important lives only there.

## Sync (done)
- Only `synced.sqlite` syncs, through SQLiteData's `SyncEngine`, to
  `iCloud.com.ytfc.Breve` (private database, zone
  `co.pointfree.SQLiteData.defaultZone`). Live app only; previews and tests
  don't sync. If the engine can't start, the app runs without sync and
  reports why.
- **Status:** a footer at the bottom of the sidebar: Syncing… / Up to date /
  Couldn't sync / iCloud unavailable, with the last sync time. Clicking it,
  or File › Sync Now (⌥⌘R), syncs now.
- **Promptness:** the app registers for push notifications and fetches as
  soon as one arrives, and whenever Breve becomes active. Any change to a
  synced table (edits, renames, moves, tags, trash; observed with GRDB's
  `DatabaseRegionObservation` in `BreveSync.observeChanges`) is sent about
  a second after the last one. Changes reach a Breve that's frontmost on
  the other Mac in a second or two. In the background, pushes are low
  priority, so Breve also fetches every 30 seconds while it isn't active
  (App Nap may stretch that).
- **Deleting folders is two steps.** iCloud refuses to delete a folder while
  a note there still refers to it (for example when the note's own change
  failed in the same batch), and SQLiteData then restores the folder. So
  deleting marks the folders `isPendingDeletion` (hidden everywhere, and
  synced) and trashes their notes; `Folder.purgePendingDeletions` deletes
  them after the next upload, at launch and when Breve becomes active. A
  refused delete brings the folder back still marked, so it stays hidden
  and goes next time. Anything added to such a folder from another Mac in
  the meantime moves to the top level.
- **Incoming changes in the editor:** the open note's text is observed.
  With nothing waiting to be saved, a change from another Mac (or another
  window) is swapped in place, keeping the cursor, scroll and undo history.
  Otherwise the user's edit wins when saved, and `Note.saveEdit` first keeps
  the other text as a "Changed elsewhere" revision.
- **Moving between roots:** `Transfer.move` copies notes (revisions, tags
  merged by name, attachments) and folder subtrees into the other store,
  then deletes them from the source. IDs are kept and inserts are upserts,
  so a failure in between leaves a duplicate that moving again tidies up.
  Drag between sections, or Move to iCloud / Move to This Mac in the context
  menu; moving to This Mac asks first.
- **CloudKit Console:** fields are encrypted, so they can't be indexed or
  queried; browse with a Queryable index on `recordName`, and "Act as iCloud
  Account" (the developer Apple ID differs from the iCloud one).
- **Later:**
  - Deploy the CloudKit schema to production before any release build.
  - Warn if the open note is permanently deleted on another Mac.

## UI
Single window by default, with two columns (`NavigationSplitView`): a
sidebar and the note pane.

- **Sidebar modes** (a switcher at the top, like VS Code's Activity Bar):
  - **Files:** a tree of folders *and* notes, with two top-level sections,
    "iCloud" and "On This Mac". Notes are titled by their first heading.
    Each section ends with its store's Trash (with a count), expanding to
    the trashed notes, newest first, each showing the days it has left.
    Right-click: Put Back, Delete Immediately…, and Empty Trash… on the
    Trash row; Delete on a trashed note offers to delete it for good.
    Trashed notes can't be dragged. A selected trashed note shows read-only
    under a banner with the days left, Put Back and Delete Immediately….
  - **Search:** results grouped by note, with matching lines shown
  - **Tags:** each tag (merged across both stores by name, ignoring case) with
    its note count, expanding to show its notes. Right-click a tag to rename
    it (renaming onto an existing name merges them) or delete it everywhere;
    right-click a note to add a tag or remove that one.
- **Multi-select:** ⌘-click and ⇧-click in Files, Words search results and
  Tags. Trash, move, Add Tag… (⌃⌘T) and the inspector act on every selected
  note; the note pane shows how many items are selected.
- **Note pane:** CodeMirror editor with an Edit / Split / Preview switch, and
  a small status bar (word count, cursor position)
- **Sidebar footer:** iCloud sync status (see Sync). While syncing it shows
  progress: records still to upload (never-sent sync metadata, read through
  the metadatabase attached to every connection), or notes downloaded so far
  (CloudKit gives no total).
- **Inspector** (`.inspector`, hideable, ⌥⌘0, on the right): tags as an
  `NSTokenField` with autocomplete, location, dates, and History (newest
  50, then Show All). Clicking a version shows it in the note pane under a
  banner with Show Changes, Copy Text, Restore as New Note, Restore and
  Done (Esc). Later: sync status. With several notes selected it shows the
  tags they all share (adding or removing a token applies to all) and the
  tags only some have, with buttons to add to all or remove from all.
- **Quick Open (⌘P, done):** fuzzy-matches note titles in both stores
  (word starts and consecutive runs rank higher, ties go to the newest);
  with no query, the most recently edited notes. A sheet with an
  `NSTextField` (↑/↓, Return, Esc via the field editor's commands) over an
  `NSTableView` that owns the selection; double-click opens. ⌘P replaces
  Print.
- **Command palette** (⇧⌘P, File › Command Palette…): the same panel as
  Quick Open, listing every enabled command from the real menu bar (read
  when it opens, so it's always in step with the menus), with its menu path
  and shortcut. Fuzzy matching on the title, then on the menu path ("tab
  ins"); recently run commands first. The chosen item runs through
  `NSMenu.performActionForItem(at:)` after the panel closes, so it acts on
  the window. Ranking is in BreveCore (`CommandPalette.swift`).
- **Open in New Tab/Window** using native macOS window tabs; no custom tabs
- Keep selection and navigation state out of the views, so a three-column
  layout (separate note list) can be added later without a rewrite

## Milestones
1. **Core** (done): the BreveCore package, schema and migrations for both
   databases, folder and note operations, FTS5 plain search, tests
2. **Mac UI** (done): two-column `NavigationSplitView` with the Files tree,
   the CodeMirror bridge, autosave, Edit/Split/Preview, sidebar Search mode
2b. **Search and import** (done): exact and regex search, Import from Apple
   Notes
3. **Organization** (done): tags (inspector, Tags mode), multi-select,
   revision history, Quick Open, command palette (added after milestone 5).
4. **Sync** (done): iCloud through SyncEngine, the editor following changes
   made elsewhere, moving between roots. Tested on two Macs.
5. **Rich content** (done): attachments and images (paste, drop, Attach
   File, thumbnails, Quick Look, Apple Notes images and files), tables
   (editing, copy/paste, CSV, Preview), export to a folder of `.md` files, Back Up Now.
6. **iOS/iPadOS**

## Prerequisites
- A paid Apple Developer Program team selected in Xcode, for the iCloud
  capability (needed by milestone 4). Done: team WQP64UMR82, bundle ID
  com.ytfc.Breve.
- CloudKit container: `iCloud.com.ytfc.Breve`, with iCloud (CloudKit) and
  Push Notifications capabilities, in `Breve/Breve.entitlements`. Done.
