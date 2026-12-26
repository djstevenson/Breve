import Foundation
import SQLiteData

/// Copies of a database, made before risky moments: turning on sync for the first time, and
/// when the iCloud account changes (the sync engine then deletes the synced data locally).
/// Only the newest 10 of each kind are kept. Back Up Now copies both databases on request.
public enum Backup {
  /// Writes a consistent copy of `database` (using SQLite's online backup) to
  /// `directory/<name>-<timestamp>.sqlite`, and returns its URL.
  @discardableResult
  public static func copy(
    of database: any DatabaseReader,
    named name: String,
    to directory: URL,
    now: Date = Date()
  ) throws -> URL {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let timestamp = now.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false))
      .replacingOccurrences(of: ":", with: "")
    var url = directory.appending(path: "\(name)-\(timestamp).sqlite")
    var suffix = 2
    while FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) {
      url = directory.appending(path: "\(name)-\(timestamp)-\(suffix).sqlite")
      suffix += 1
    }
    try write(database, to: url)
    // Old copies of the same kind aren't worth failing over.
    withErrorReporting { try prune(directory) }
    return url
  }

  /// Back Up Now: a new folder in `folder`, e.g. "Breve Backup 2026-12-26 1530", holding
  /// consistent copies of synced.sqlite and local.sqlite. Returns the new folder.
  @discardableResult
  public static func now(_ databases: BreveDatabases, to folder: URL, now: Date = Date()) throws -> URL {
    let existing = (try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []
    let backup = folder.appending(path: Export.folderName("Breve Backup", now: now, existing: Set(existing)), directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: false)
    try write(databases.synced, to: backup.appending(path: "synced.sqlite"))
    try write(databases.local, to: backup.appending(path: "local.sqlite"))
    return backup
  }

  /// Deletes all but the newest `keep` copies of each kind (`synced-before-update`,
  /// `synced-before-sync`…) in `directory`. Other files are left alone.
  public static func prune(_ directory: URL, keep: Int = 10) throws {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) ?? []
    let copies = names.compactMap { name -> (kind: String, order: String, name: String)? in
      guard let match = name.wholeMatch(of: /(.+)-(\d{4}-\d{2}-\d{2}T\d{6}Z?)(?:-(\d+))?\.sqlite/) else { return nil }
      let suffix = Int(match.output.3 ?? "1") ?? 1
      // Timestamps sort as text; pad the suffix so "-10" sorts after "-9".
      return (String(match.output.1), "\(match.output.2)-\(String(format: "%06d", suffix))", name)
    }
    for (_, group) in Dictionary(grouping: copies, by: \.kind) {
      for copy in group.sorted(by: { $0.order > $1.order }).dropFirst(keep) {
        try FileManager.default.removeItem(at: directory.appending(path: copy.name))
      }
    }
  }

  /// Writes a copy of `database` to a new file at `url`, using SQLite's online backup.
  private static func write(_ database: any DatabaseReader, to url: URL) throws {
    let destination = try DatabaseQueue(path: url.path(percentEncoded: false))
    try database.backup(to: destination)
    try destination.close()
  }
}
