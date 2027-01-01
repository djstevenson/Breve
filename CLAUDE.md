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
- Own sync server (merged to main; being deployed): design in
  SYNC-API.md. Shared wire types in BreveSyncAPI (Foundation only, must
  build on Linux; never imports BreveCore/SQLiteData/GRDB/CloudKit/Vapor);
  the Vapor + Postgres server is BreveServer. Both use local path
  dependencies.

## Working rules
- Build and run tests after each change
- Ask before adding dependencies
- Tests: `swift test --package-path BreveCore` (Xcode's ⌘U doesn't run
  local package tests)
- BreveSyncAPI tests: `swift test --package-path BreveSyncAPI`, and on
  Linux (target: Ubuntu 26.04 "resolute", same Swift as the Mac):
  `docker run --rm -v "$PWD/BreveSyncAPI":/pkg -w /pkg swift:6.4.4-resolute
  swift test --scratch-path /tmp/build` (Docker runs through Colima:
  `colima start` first)
- BreveServer (in BreveServer/): `docker compose up -d db` (Postgres 18 on
  localhost:5433, databases breve and breve_test), then `swift test`, or
  `swift run breve-server migrate --yes`, `swift run breve-server devices
  add "Name"` (prints the token once), `swift run breve-server serve`,
  `swift run breve-server purge-tombstones`. Tests wipe breve_test and run
  serialized. Linux: `docker compose --profile server build server` (image
  from BreveServer/Dockerfile, context = repo root); Linux tests from the
  repo root: `docker run --rm --network breveserver_default -v "$PWD":/repo
  -w /repo/BreveServer -e DATABASE_URL='postgres://breve:breve@db:5432/breve_test?sslmode=disable'
  swift:6.4.4-resolute swift test --scratch-path /tmp/build`.
- Deploying BreveServer: GitHub Actions (.github/workflows/server-image.yml) builds the
  amd64 image to ghcr.io/djstevenson/breve-server on pushes that touch the server; the
  Linode (Ubuntu 26.04) runs it and postgres:18 with docker compose in /srv/breve, behind
  its native Nginx (breve.ytfc.com). Files and steps: BreveServer/deploy/ (DEPLOY.md). Workflow changes
  can't be pushed from Xcode's agent (no SSH key, no `workflow` scope): the user pushes.
- Two-Mac test of the Breve server over the LAN: in BreveServer/,
  `BREVE_SERVER_BIND=0.0.0.0 docker compose --profile server up -d --build`,
  then `docker compose --profile server run --rm server devices add "Name"`
  per Mac. In Breve › Settings › Sync choose Breve Server, enter
  `http://localhost:8080` (this Mac) or `http://<this Mac>.local:8080` (the
  other), paste the token, Test Connection, Apply, Relaunch. Plain http is
  allowed only for local addresses (NSAllowsLocalNetworking).
- Sync end-to-end (real server in-process + BreveCore's ServerSyncEngine on
  two in-memory Macs): `swift test --package-path SyncIntegration` with the
  db container up. Shares breve_test, so don't run it alongside BreveServer's
  tests.
- Done: core, Mac UI, exact/regex search, Apple Notes import, tags
  (inspector + Tags sidebar), multi-select, revision history, Quick Open,
  iCloud sync (milestone 4, tested on two Macs), attachments (milestone 5a,
  including Apple Notes images and files), two-step folder delete, Trash
  view (30-day auto-delete), tables (editing, copy/paste, CSV; JS tests:
  `npm test` in EditorWeb), export to Markdown files, Back Up Now (so
  milestone 5 is done), command palette (⇧⌘P), sync server
  (BreveSyncAPI + BreveServer) and the client sync engine (BreveCore
  ServerSync/) and the app side (Settings › Sync chooses iCloud, Breve
  Server or Off, applied on relaunch; token in the Keychain; WebSocket;
  sidebar status). A Mac's sync state is tied to the server's serverID, so
  a new or wiped server means a fresh first-sync merge. Next: deploy to the
  Linode (BreveServer/deploy/DEPLOY.md), then test on two Macs.
- Sync can only be tested by hand on two Macs; the second Mac builds from
  a clone of this repo.
- Each feature goes on its own branch (feature/…); the user merges to main
  via a GitHub PR.
