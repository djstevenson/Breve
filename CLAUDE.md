# Breve
Markdown notes app. Mac only for now; iOS and iPadOS later.

## Decisions
- SwiftUI, Swift Testing
- Storage: SQLiteData (Point-Free), not SwiftData
- Two databases, same schema: synced.sqlite and local.sqlite
- UUID primary keys; no other UNIQUE constraints
- Sidebar roots "iCloud" (synced.sqlite) and "On This Mac" (local.sqlite);
  sync is decided by root. No references between the two databases.
  Moving between roots = delete in one, insert in the other.
- Tags are separate metadata (never parsed from the body). They exist in
  each database and are merged by name, ignoring case.
- Keep revision history for every note; revisions are insert-only and sync.
  Diffs read old → new (red removed since, green added since)
- Attachments in their own table (BLOB), referenced from Markdown as
  breve-attachment://<uuid>
- Conflicts: newest wins; revisions make the loser recoverable
- Sync: SQLiteData SyncEngine, synced.sqlite only (live app only).
  SyncEngine rejects self-referencing tables, so folders.parentID isn't a
  foreign key. Deleting a folder marks it isPendingDeletion (hidden by
  Folder's default scope) and a later purge deletes it, so iCloud can't
  refuse the delete and resurrect it. Back up before migrations and before the first sync.
- Editor: CodeMirror 6 in a WKWebView
- Search: FTS5 (unicode61 for words, trigram for exact substrings),
  plus a full scan for regexes. FTS tables are never synced.
  Sidebar modes: Words | Exact | Regex, with Match Case.
- Preview treats a single newline as a line break (markdown-it breaks: true)
- Import from Apple Notes: a user-installed AppleScript in
  ~/Library/Application Scripts/com.ytfc.Breve, run with
  NSUserAppleScriptTask (the sandbox blocks Apple Events to Notes).
  HTML → Markdown by our own converter (EditorWeb/src/import.js).
  Obsidian import is dropped for now.
- Full plan: PLAN.md
- Models, storage and search go in a local package, BreveCore,
  with no UI code

## Working rules
- Build and run tests after each change
- Ask before adding dependencies
- Tests: `swift test --package-path BreveCore` (Xcode's ⌘U doesn't run
  local package tests)
- Done: core, Mac UI, exact/regex search, Apple Notes import, tags
  (inspector + Tags sidebar), multi-select, revision history, Quick Open,
  iCloud sync (milestone 4, tested on two Macs), attachments (milestone 5a,
  including Apple Notes images and files), two-step folder delete, Trash
  view (30-day auto-delete), tables (editing, copy/paste, CSV; JS tests:
  `npm test` in EditorWeb), export to Markdown files, Back Up Now (so
  milestone 5 is done), command palette (⇧⌘P). Next: discuss our own sync
  backend (Vapor) vs. iOS.
- Sync can only be tested by hand on two Macs; the second Mac builds from
  a clone of this repo.
- Each feature goes on its own branch (feature/…); the user merges to main
  via a GitHub PR.
