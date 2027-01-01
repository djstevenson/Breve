# Breve sync server: API design (draft)

Our own sync server, replacing iCloud for `synced.sqlite`.
- **Why:** first sync through CloudKit is slow, and building the server is a chance to learn
  Vapor.
- **Who it's for:** one user, a few devices (two Macs now, iOS later).
- **What stays the same:** `local.sqlite` never syncs.

## Decisions
- **Layout** (in this repo):
  - `BreveSyncAPI/` holds the shared types. It uses Foundation only and builds on macOS and
    Linux.
  - `BreveServer/` is the Vapor package.
  - The app and the server both depend on `BreveSyncAPI` by local path, so nothing is
    published.
- **Server:** Vapor, with PostgreSQL through Fluent, on the Linode. Caddy sits in front for
  HTTPS (Let's Encrypt), which needs a hostname pointing at the Linode.
- **Privacy:** TLS in transit, readable on the server's disk. No end-to-end encryption, so the
  server can resolve conflicts itself.
- **Live updates:** a WebSocket per running app, which tells it "something changed"; the app
  then pulls. APNs can be added later for iOS in the background.
- **Auth:** a bearer token for each device, issued by a server command and stored in the
  Keychain. Each token can be revoked on its own.

## Model
- **Records.** Everything that syncs is a record of one of six kinds, matching the app's
  synced tables:

  | Kind | Fields (besides `id`) |
  | --- | --- |
  | `folder` | parentID?, name |
  | `note` | folderID?, body, createdAt, modifiedAt, isTrashed, trashedAt? |
  | `revision` | noteID, body, createdAt, deviceName |
  | `tag` | name |
  | `noteTag` | noteID, tagID |
  | `attachment` | noteID, filename, uti, createdAt, sha256, size |

- **What isn't sent:**
  - `title` is derived from the body.
  - `isPendingDeletion` was only needed for CloudKit.
  - Attachment bytes travel separately as blobs (see below).
- **Sync metadata.** Every record also carries:
  - `seq` (Int64): set by the server. It comes from a single global sequence, so it's unique
    and increases with every accepted write.
  - `changedAt` (Date): set by the device that made the change. It's used for "newest wins".
  - `deleted` (Bool): a tombstone. A deleted record keeps its `id`, `seq` and `changedAt` and
    drops its fields.
  - `deviceID`: which device made the change. The server sets it from the token.
- **The cursor** is simply the highest `seq` a device has applied. It only means something
  on the server it came from: see `serverID` below.

In Swift these types live in the `BreveSyncAPI` package (`SyncRecord`, `PushResult`,
`SyncAPI.makeEncoder()`, and so on). A record is a `Codable` struct whose payload is an enum
with one case for each kind (simplified here; the package is the reference):

```swift
public struct SyncRecord: Codable, Sendable, Hashable {
  public var id: UUID
  public var seq: Int64?          // nil when pushing
  public var changedAt: Date
  public var deleted: Bool
  public var payload: Payload?    // nil when deleted
  public enum Payload: Codable, Sendable, Hashable {
    case folder(Folder), note(Note), revision(Revision), tag(Tag), noteTag(NoteTag), attachment(Attachment)
  }
}
```

The JSON for a record looks like this:
- dates are ISO 8601 in UTC with milliseconds;
- IDs are UUIDs;
- optional fields that are nil are left out;
- `changedAt` is rounded to the millisecond (`SyncAPI.normalized`), so it compares equal
  after a round trip.

```json
{ "id": "…", "seq": 3456, "changedAt": "2026-12-27T10:15:02.123Z", "deleted": false,
  "kind": "note", "note": { "body": "# Tea\n…", "createdAt": "…",
  "modifiedAt": "…", "isTrashed": false } }
```

## Endpoints
All paths start with `/v1`. Every request carries `Authorization: Bearer <device token>`.
Request and response bodies are JSON, gzip-compressed.

| Method and path | Purpose |
| --- | --- |
| `GET /v1/info` | Server and API version, the server's `serverID`, the current highest `seq`, and this device's name. The `serverID` is random, made when the server's database is created and kept through a `pg_dump` restore; a database made afresh gets a new one. The app checks it at the start of every sync cycle. |
| `GET /v1/changes?after=<seq>&limit=<n>` | Pull. Returns records with `seq > after`, in `seq` order: `{ records, next, hasMore }`. `limit` defaults to 1000 and is at most 5000. |
| `GET /v1/snapshot?limit=<n>&page=<token>` | First sync. Every live record (no tombstones), parents first (folders, tags, notes, noteTags, revisions, attachments), paged, plus the `seq` to continue from with `/changes`. `page` is the opaque `nextPage` token from the previous page (absent on the first); `nextPage` is null on the last. Records changed during the snapshot may or may not appear in it, but the pull from `resumeSeq` always delivers them. |
| `POST /v1/changes` | Push a batch (up to 1000) of `{ record, baseSeq }`. Returns one result per record (see Conflicts). The whole batch is applied in one transaction. |
| `PUT /v1/blobs/{sha256}` | Upload attachment bytes (at most 50 MB, `SyncAPI.maximumBlobSize`). The server checks the hash (400 if it doesn't match) and answers 204. Repeating an upload is harmless. |
| `HEAD /v1/blobs/{sha256}` | Ask whether the server has a blob, to skip uploading it again: 200 with its Content-Length, or 404. |
| `GET /v1/blobs/{sha256}` | Download attachment bytes. |
| `GET /v1/events` (WebSocket) | The server sends `{"type":"changed","seq":N}` after each accepted push, and pings every 30 s. The app pulls when it receives a message and whenever it reconnects. |

- **Errors** use the HTTP status (400 for a bad snapshot page token, 401 for a revoked or
  unknown token, 409 for a conflict on a whole request, 410 for a pull from before the
  tombstone purge point, 413 for a push of more than 1000 records, 426 for an API version
  that's too old) plus a JSON body: `{ "reason": "…" }`.
- **Device admin** is not part of the HTTP API. It's a server command:

  ```
  breve-server devices add "Work Mac"     # prints the token once
  breve-server devices list
  breve-server devices revoke <id>
  ```

## Pushing and conflicts
- **What gets pushed.** The app records every local change to a synced table in an outbox,
  using triggers like the FTS ones (never synced). It pushes each changed record with
  `baseSeq`, the `seq` it last had from the server (nil if the record is new).
- **What the server does with each record:**
  - **`baseSeq` matches the stored `seq`** (or the record is new): apply it, give it a new
    `seq`, and return `applied(seq)`.
  - **The stored record already equals the incoming one** (a push being retried after a
    dropped connection): return `applied(seq)` without writing anything.
  - **Otherwise it's a conflict, and the newest `changedAt` wins:**
    - **The incoming record wins:** apply it and return `applied(seq)`.
    - **The incoming record loses:** return `superseded(record)` with the server's version,
      which the app stores in place of its own.
    - **Keeping the losing text:** for notes, if the losing body differs from the winning
      one, the server saves it as a new `revision` (with the losing device's name plus
      "(conflict)"). That revision syncs to everyone, as the "newest wins; revisions make the
      loser recoverable" rule requires.
  - **Some records are refused.** The server returns `rejected(reason)` when the record is
    invalid, or when it's an attachment whose blob hasn't been uploaded yet. The app fixes the
    cause and tries again later.
- **Revisions and noteTags never conflict:** revisions are only ever inserted, and noteTags are
  only inserted or deleted.
- **Pulls skip changes that are waiting in the outbox.** If a pulled record also has a change
  waiting in the outbox, the outbox wins; the push that follows resolves it.

## Ordering and references
- **The server doesn't enforce foreign keys between records.** As with CloudKit, a batch or a
  page can mention a note before its folder.
- **First sync** uses `/snapshot`, which sends parents before children.
- **Incremental pulls** fetch every page and apply them together in one transaction with
  `PRAGMA defer_foreign_keys = ON`. Before committing, the app repairs references that still
  point nowhere, using its existing "missing parent" rules:
  - a note whose folder is missing goes to the top level;
  - a folder whose parent is missing goes to the top level;
  - a noteTag or revision whose note is missing is dropped.
- **Pushes send parents first.** The app pushes folders before notes before noteTags, and so
  on.
- **The order of `seq` numbers must match the order of commits.** Pushes take a Postgres
  advisory lock (`pg_advisory_xact_lock`), so a slower transaction can't commit a lower `seq`
  after a reader has already moved past it. With one user, the cost is nothing.

## Attachments
- **Blobs are content-addressed by SHA-256.** Copies (for example from Restore as New Note)
  share one blob, and a repeated upload is harmless. The server stores blobs as files
  (`blobs/ab/cd/<hash>`), not in Postgres.
- **Pushing an attachment:** `HEAD` to see whether the server already has the blob, `PUT` it if
  not, then push the record.
- **Pulling an attachment:** the app downloads the blob first and inserts the attachment row
  only once it has the bytes, because `attachments.data` is NOT NULL. Downloads run in
  parallel, after the text records, so notes appear quickly.

## Deletions and tombstones
- **Tombstones are kept for 180 days** after the server stored them. `breve-server
  purge-tombstones` (run daily by cron or a systemd timer) deletes older ones and records the
  highest seq it deleted as the purge point.
- **A device whose cursor is below the purge point** gets `410 Gone` from `/changes`, and does a fresh
  `/snapshot`. Its outbox is kept and pushed afterwards.
- **No two-step folder delete is needed.** It existed only because of CloudKit, so
  `isPendingDeletion` can be retired once iCloud sync is gone.

## Server data (Postgres, Fluent)
- **Data tables** mirror the record kinds: `folders`, `notes`, `revisions`, `tags`,
  `note_tags` and `attachments`.
  - Each has the kind's fields plus `seq BIGINT` (indexed), `changed_at`, `deleted` and
    `device_id`.
  - `seq` comes from one shared Postgres sequence.
  - A pull reads `seq > after ORDER BY seq LIMIT n` from each table, merges the results, and
    keeps the first n.
- **`devices`** holds id, name, token hash (SHA-256; the token itself is never stored),
  created_at, last_seen_at and revoked_at.
- **Backups:** a nightly `pg_dump`, plus copying the blobs directory.

## The client (BreveCore `ServerSync/`)
- **`ServerSyncEngine`** runs one cycle per `sync()`: on the first sync it takes the snapshot,
  then it pushes, pulls, and downloads attachment bytes. A `sync()` made during a cycle
  causes one more cycle.
- **The outbox triggers** are installed only when the engine starts (server mode). While the
  engine writes what it pulled, they're switched off (`temp.syncApplying`).
  - Each change records the time in milliseconds (the record's `changedAt`) and bumps a
    `version`, so a change made while a push is on its way stays queued.
  - The outbox holds only the ID. The record is read from its table when it's pushed: a
    missing row, or a folder pending deletion, goes as a tombstone.
- **First sync merges:**
  - **On both:** the server's version wins. If a local note's text differed, it's kept first
    as a "<device> (conflict)" revision, which is uploaded.
  - **Only on this Mac:** queued and uploaded. With an empty server, that's everything.
  - **Edits made after the engine started** are ordinary outbox changes, so newest wins.
- **Each cycle starts by checking `serverID`** (`GET /v1/info`). If it isn't the one this
  Mac's sync state belongs to, the state means nothing here. That happens when the Mac
  switched to another server, when this server's database was made afresh, or when the state
  is from before servers had IDs. The engine then:
  - backs up synced.sqlite (`synced-before-server-change`);
  - forgets the cursor, the remembered seqs and the pending attachments;
  - clears any rejections in the outbox;
  - does a first-sync merge.

  Without this, the Mac would ask only for changes after a seq the server may never have
  reached, and would never upload what it already has.
- **After a 410** the engine takes the snapshot again and keeps the outbox. Records it had
  synced before but that aren't in the snapshot were deleted elsewhere, so they're deleted
  here.
- **Repairs after a pull** also move a note to the top level when its folder is waiting to be
  deleted on this Mac (it would otherwise be hidden).
- **Errors:** a rejected `invalid` record stays in the outbox with its reason and isn't sent
  again until it changes. A `missingBlob` rejection is retried on the next sync.
- **Tests:**
  - BreveCore's tests use an in-memory fake server.
  - `SyncIntegration/` runs the real server in-process, with two in-memory Macs talking to it
    over HTTP.

## Moving off iCloud (not part of the API)
- Breve › Settings › Sync chooses the sync mode: iCloud, Breve Server or Off. It takes effect
  when Breve relaunches. Switching to the server backs up synced.sqlite before the first
  sync; going back to iCloud backs it up and forgets the server sync state (iCloud picks up
  where it stopped, so changes made meanwhile reach iCloud only when those notes are edited).
- To switch:
  1. One Mac switches first; its first sync uploads everything (the server is empty).
  2. The other Macs switch too. Their first sync merges with the snapshot (see "The
     client").
  3. CloudKit sync is off on any Mac not set to iCloud (no engine is created).
- Until the server has proved itself, iCloud stays available.

## Open questions
1. ~~Public or private?~~ Decided: public, at `breve.ytfc.com`, behind the Linode's existing
   Nginx with Let's Encrypt. (Tailscale was ruled out: it may not be allowed on the work Mac,
   and could clash with its VPN.) Deployment: BreveServer/deploy/DEPLOY.md.
2. Should the server keep a full history of every record (an audit log), on top of note
   revisions? It's cheap, and handy for debugging sync.
