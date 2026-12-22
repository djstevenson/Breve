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
- Keep revision history for every note; revisions are insert-only and sync
- Attachments in their own table (BLOB), referenced from Markdown as
  breve-attachment://<uuid>
- Conflicts: newest wins; revisions make the loser recoverable
- Editor: CodeMirror 6 in a WKWebView
- Search: FTS5 (unicode61 for words, trigram for exact substrings),
  plus a full scan for regexes. FTS tables are never synced.
- Full plan: PLAN.md
- Models, storage and search go in a local package, BreveCore,
  with no UI code

## Working rules
- Build and run tests after each change
- Ask before adding dependencies
- Current milestone: folders, notes, editor, plain search. No sync yet.
