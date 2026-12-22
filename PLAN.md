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
  UNIQUE constraints, defaults on every NOT NULL column.
- Conflicts: newest version wins. Revision history makes the losing version
  recoverable.

## Schema (BreveCore)

| Table | Columns |
| --- | --- |
| `folders` | id, parentID (nullable), name, position |
| `notes` | id, folderID, body, createdAt, modifiedAt, isTrashed |
| `noteRevisions` | id, noteID, body, createdAt, deviceName |
| `tags` | id, name, color (nullable) |
| `noteTags` | id, noteID, tagID |
| `attachments` | id, noteID, filename, uti, data (BLOB), createdAt |
| `notes_fts` | FTS5 (unicode61, remove_diacritics), kept current by triggers, never synced |
| `notes_trigram` | FTS5 (trigram) for exact substring search, kept current by triggers, never synced |

- **Titles** come from the first heading or line. There's no separate title field.
- **Tags** are metadata only. Text like `#word` in the body isn't parsed as a tag.
- **Revisions** are insert-only and synced. A new revision is saved per
  editing session (about 30 seconds idle, or when switching notes), not per
  keystroke. Pruning comes later because revisions use iCloud storage.
- **Attachments** are stored in their own table so note rows stay small. The
  Markdown refers to them as `![](breve-attachment://<uuid>)`. The WKWebView
  serves them through a `WKURLSchemeHandler`. Before milestone 4, check that
  SyncEngine syncs BLOB columns as CKAssets.

## Editor
- CodeMirror 6, `@codemirror/lang-markdown` with GFM, bundled with esbuild
  into one JS file that ships as an app resource
- Swift ↔ JS bridge over `WKScriptMessageHandler` with JSON messages
  (`load`, `changed`, `selection`, `command`). Saves are debounced on the
  Swift side.
- Preview: a side-by-side pane first; Obsidian-style inline preview using
  CM6 decorations maybe later
- Tables: copying puts Markdown, tab-separated text and HTML on the
  pasteboard. Pasting tab-separated text (from Numbers or Excel) creates a
  Markdown table.
- Images: drag and drop or paste creates an attachment row and inserts a link

## Search

| Mode | How |
| --- | --- |
| Plain text | FTS5 unicode61, prefix matching, bm25 ranking |
| Exact substring | FTS5 trigram for queries of 3+ characters; full scan for shorter ones |
| Regex | Full scan with `NSRegularExpression`, off the main thread, cancellable |

Searches query both databases and merge the results.

## Milestones
1. **Core:** the BreveCore package, schema and migrations for both
   databases, folder and note operations, FTS5 plain search, tests
2. **Mac UI:** three-column `NavigationSplitView`, the CodeMirror bridge,
   autosave
3. **Organization:** tags, revision history UI, exact and regex search,
   preview pane
4. **Sync:** iCloud through SyncEngine, moving between roots, attachments
   synced as assets
5. **Rich content:** attachments and images in the editor, table
   copy/paste, export to a folder of `.md` files, "back up now"
6. **iOS/iPadOS**

## Prerequisites
- A paid Apple Developer Program team selected in Xcode, for the iCloud
  capability (needed by milestone 4). Done: team WQP64UMR82, bundle ID
  com.ytfc.Breve.
- CloudKit container: `iCloud.com.ytfc.Breve` (confirmed). Turn it on in
  milestone 4.
