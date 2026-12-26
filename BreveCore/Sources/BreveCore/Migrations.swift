import Foundation
import SQLiteData

extension DatabaseMigrator {
  /// The migrator shared by both databases (synced.sqlite and local.sqlite have the same schema).
  ///
  /// `eraseDatabaseOnSchemaChange` is deliberately *not* enabled, even in DEBUG: the developer
  /// uses debug builds with real notes, so schema changes must always go through migrations.
  static var breve: DatabaseMigrator {
    var migrator = DatabaseMigrator()

    migrator.registerMigration("Create initial tables") { db in
      try #sql(
        """
        CREATE TABLE "folders" (
          "id" TEXT PRIMARY KEY NOT NULL ON CONFLICT REPLACE DEFAULT (uuid()),
          "parentID" TEXT REFERENCES "folders"("id") ON DELETE CASCADE,
          "name" TEXT NOT NULL ON CONFLICT REPLACE DEFAULT ''
        ) STRICT
        """
      )
      .execute(db)

      try #sql(
        """
        CREATE TABLE "notes" (
          "id" TEXT PRIMARY KEY NOT NULL ON CONFLICT REPLACE DEFAULT (uuid()),
          "folderID" TEXT REFERENCES "folders"("id") ON DELETE CASCADE,
          "title" TEXT NOT NULL ON CONFLICT REPLACE DEFAULT '',
          "body" TEXT NOT NULL ON CONFLICT REPLACE DEFAULT '',
          "createdAt" TEXT NOT NULL ON CONFLICT REPLACE DEFAULT CURRENT_TIMESTAMP,
          "modifiedAt" TEXT NOT NULL ON CONFLICT REPLACE DEFAULT CURRENT_TIMESTAMP,
          "isTrashed" INTEGER NOT NULL ON CONFLICT REPLACE DEFAULT 0
        ) STRICT
        """
      )
      .execute(db)

      try #sql(
        """
        CREATE TABLE "noteRevisions" (
          "id" TEXT PRIMARY KEY NOT NULL ON CONFLICT REPLACE DEFAULT (uuid()),
          "noteID" TEXT NOT NULL REFERENCES "notes"("id") ON DELETE CASCADE,
          "body" TEXT NOT NULL ON CONFLICT REPLACE DEFAULT '',
          "createdAt" TEXT NOT NULL ON CONFLICT REPLACE DEFAULT CURRENT_TIMESTAMP,
          "deviceName" TEXT NOT NULL ON CONFLICT REPLACE DEFAULT ''
        ) STRICT
        """
      )
      .execute(db)

      try #sql(
        """
        CREATE TABLE "tags" (
          "id" TEXT PRIMARY KEY NOT NULL ON CONFLICT REPLACE DEFAULT (uuid()),
          "name" TEXT NOT NULL ON CONFLICT REPLACE DEFAULT ''
        ) STRICT
        """
      )
      .execute(db)

      try #sql(
        """
        CREATE TABLE "noteTags" (
          "id" TEXT PRIMARY KEY NOT NULL ON CONFLICT REPLACE DEFAULT (uuid()),
          "noteID" TEXT NOT NULL REFERENCES "notes"("id") ON DELETE CASCADE,
          "tagID" TEXT NOT NULL REFERENCES "tags"("id") ON DELETE CASCADE
        ) STRICT
        """
      )
      .execute(db)

      try #sql(
        """
        CREATE TABLE "attachments" (
          "id" TEXT PRIMARY KEY NOT NULL ON CONFLICT REPLACE DEFAULT (uuid()),
          "noteID" TEXT NOT NULL REFERENCES "notes"("id") ON DELETE CASCADE,
          "filename" TEXT NOT NULL ON CONFLICT REPLACE DEFAULT '',
          "uti" TEXT NOT NULL ON CONFLICT REPLACE DEFAULT '',
          "data" BLOB NOT NULL,
          "createdAt" TEXT NOT NULL ON CONFLICT REPLACE DEFAULT CURRENT_TIMESTAMP
        ) STRICT
        """
      )
      .execute(db)

      try #sql(
        """
        CREATE VIRTUAL TABLE "noteTexts" USING fts5(
          "noteID" UNINDEXED,
          "title",
          "body",
          tokenize = 'unicode61 remove_diacritics 2'
        )
        """
      )
      .execute(db)
    }

    migrator.registerMigration("Create foreign key indexes") { db in
      for (index, table, column) in [
        ("idx_folders_parentID", "folders", "parentID"),
        ("idx_notes_folderID", "notes", "folderID"),
        ("idx_noteRevisions_noteID", "noteRevisions", "noteID"),
        ("idx_noteTags_noteID", "noteTags", "noteID"),
        ("idx_noteTags_tagID", "noteTags", "tagID"),
        ("idx_attachments_noteID", "attachments", "noteID"),
      ] {
        try #sql(
          """
          CREATE INDEX IF NOT EXISTS \(quote: index) ON \(quote: table)(\(quote: column))
          """
        )
        .execute(db)
      }
    }

    migrator.registerMigration("Create trigram index") { db in
      try #sql(
        """
        CREATE VIRTUAL TABLE "noteTrigrams" USING fts5(
          "noteID" UNINDEXED,
          "body",
          tokenize = 'trigram case_sensitive 0'
        )
        """
      )
      .execute(db)
      // Index the notes that existed before this migration.
      try #sql(
        """
        INSERT INTO "noteTrigrams" ("noteID", "body") SELECT "id", "body" FROM "notes"
        """
      )
      .execute(db)
    }

    // Before sync: a note whose folder is deleted moves to the top level instead of being
    // deleted with it. Otherwise a folder deleted on one Mac would also delete a note just
    // added to it on another. SQLite can't change a foreign key in place, so the table is
    // rebuilt (https://www.sqlite.org/lang_altertable.html#otheralter); GRDB's migrator turns
    // foreign key enforcement off while migrating and checks integrity afterwards.
    // `attachments` is rebuilt too, to give `data` a default like every other NOT NULL column.
    migrator.registerMigration("Keep notes when their folder is deleted") { db in
      try #sql(
        """
        CREATE TABLE "new_notes" (
          "id" TEXT PRIMARY KEY NOT NULL ON CONFLICT REPLACE DEFAULT (uuid()),
          "folderID" TEXT REFERENCES "folders"("id") ON DELETE SET NULL,
          "title" TEXT NOT NULL ON CONFLICT REPLACE DEFAULT '',
          "body" TEXT NOT NULL ON CONFLICT REPLACE DEFAULT '',
          "createdAt" TEXT NOT NULL ON CONFLICT REPLACE DEFAULT CURRENT_TIMESTAMP,
          "modifiedAt" TEXT NOT NULL ON CONFLICT REPLACE DEFAULT CURRENT_TIMESTAMP,
          "isTrashed" INTEGER NOT NULL ON CONFLICT REPLACE DEFAULT 0
        ) STRICT
        """
      )
      .execute(db)
      try #sql(
        """
        INSERT INTO "new_notes" ("id", "folderID", "title", "body", "createdAt", "modifiedAt", "isTrashed")
        SELECT "id", "folderID", "title", "body", "createdAt", "modifiedAt", "isTrashed" FROM "notes"
        """
      )
      .execute(db)
      try #sql(#"DROP TABLE "notes""#).execute(db)
      try #sql(#"ALTER TABLE "new_notes" RENAME TO "notes""#).execute(db)
      try #sql(#"CREATE INDEX IF NOT EXISTS "idx_notes_folderID" ON "notes"("folderID")"#).execute(db)

      try #sql(
        """
        CREATE TABLE "new_attachments" (
          "id" TEXT PRIMARY KEY NOT NULL ON CONFLICT REPLACE DEFAULT (uuid()),
          "noteID" TEXT NOT NULL REFERENCES "notes"("id") ON DELETE CASCADE,
          "filename" TEXT NOT NULL ON CONFLICT REPLACE DEFAULT '',
          "uti" TEXT NOT NULL ON CONFLICT REPLACE DEFAULT '',
          "data" BLOB NOT NULL ON CONFLICT REPLACE DEFAULT x'',
          "createdAt" TEXT NOT NULL ON CONFLICT REPLACE DEFAULT CURRENT_TIMESTAMP
        ) STRICT
        """
      )
      .execute(db)
      try #sql(
        """
        INSERT INTO "new_attachments" ("id", "noteID", "filename", "uti", "data", "createdAt")
        SELECT "id", "noteID", "filename", "uti", "data", "createdAt" FROM "attachments"
        """
      )
      .execute(db)
      try #sql(#"DROP TABLE "attachments""#).execute(db)
      try #sql(#"ALTER TABLE "new_attachments" RENAME TO "attachments""#).execute(db)
      try #sql(#"CREATE INDEX IF NOT EXISTS "idx_attachments_noteID" ON "attachments"("noteID")"#).execute(db)
    }

    // SQLiteData's SyncEngine doesn't allow a table that references itself, so `parentID` stops
    // being a foreign key. `Folder.trash` deletes subfolders itself, and a folder whose parent
    // is missing (deleted on another Mac) shows at the top level.
    migrator.registerMigration("Folders don't reference themselves") { db in
      try #sql(
        """
        CREATE TABLE "new_folders" (
          "id" TEXT PRIMARY KEY NOT NULL ON CONFLICT REPLACE DEFAULT (uuid()),
          "parentID" TEXT,
          "name" TEXT NOT NULL ON CONFLICT REPLACE DEFAULT ''
        ) STRICT
        """
      )
      .execute(db)
      try #sql(
        """
        INSERT INTO "new_folders" ("id", "parentID", "name")
        SELECT "id", "parentID", "name" FROM "folders"
        """
      )
      .execute(db)
      try #sql(#"DROP TABLE "folders""#).execute(db)
      try #sql(#"ALTER TABLE "new_folders" RENAME TO "folders""#).execute(db)
      try #sql(#"CREATE INDEX IF NOT EXISTS "idx_folders_parentID" ON "folders"("parentID")"#).execute(db)
    }

    // Deleting a folder is two steps (`Folder.trash`, then `Folder.purgePendingDeletions`):
    // iCloud refuses to delete a folder while a note there still refers to it, and SQLiteData
    // then restores the folder. Marking it first keeps it hidden, on every Mac, until it can go.
    migrator.registerMigration("Folders pending deletion") { db in
      try #sql(
        #"ALTER TABLE "folders" ADD COLUMN "isPendingDeletion" INTEGER NOT NULL ON CONFLICT REPLACE DEFAULT 0"#
      )
      .execute(db)
    }

    // The Trash deletes notes for good 30 days after they were trashed. Notes already in the
    // trash count from their last change, which is when they were trashed.
    migrator.registerMigration("Notes remember when they were trashed") { db in
      try #sql(#"ALTER TABLE "notes" ADD COLUMN "trashedAt" TEXT"#).execute(db)
      try #sql(#"UPDATE "notes" SET "trashedAt" = "modifiedAt" WHERE "isTrashed""#).execute(db)
    }

    // The search indexes found a note's rows by `noteID`, which FTS5 can't index, so every
    // save or delete scanned both indexes (deleting thousands of notes took seconds). Each note
    // now has a key whose integer ID is its rowid in both indexes. Not synced, like the indexes.
    migrator.registerMigration("Search index keys") { db in
      try #sql(
        """
        CREATE TABLE "noteSearchKeys" (
          "id" INTEGER PRIMARY KEY,
          "noteID" TEXT NOT NULL
        ) STRICT
        """
      )
      .execute(db)
      try #sql(#"CREATE INDEX "idx_noteSearchKeys_noteID" ON "noteSearchKeys"("noteID")"#).execute(db)
      try #sql(#"INSERT INTO "noteSearchKeys" ("noteID") SELECT "id" FROM "notes""#).execute(db)
      // Rebuild both indexes with those rowids.
      try #sql(#"DELETE FROM "noteTexts""#).execute(db)
      try #sql(
        """
        INSERT INTO "noteTexts" ("rowid", "noteID", "title", "body")
        SELECT k."id", n."id", n."title", n."body" FROM "notes" AS n JOIN "noteSearchKeys" AS k ON k."noteID" = n."id"
        """
      )
      .execute(db)
      try #sql(#"DELETE FROM "noteTrigrams""#).execute(db)
      try #sql(
        """
        INSERT INTO "noteTrigrams" ("rowid", "noteID", "body")
        SELECT k."id", n."id", n."body" FROM "notes" AS n JOIN "noteSearchKeys" AS k ON k."noteID" = n."id"
        """
      )
      .execute(db)
    }

    return migrator
  }
}
