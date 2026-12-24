import Foundation
import SQLiteData

/// Copies of a database, made before risky moments: turning on sync for the first time, and
/// when the iCloud account changes (the sync engine then deletes the synced data locally).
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
    let destination = try DatabaseQueue(path: url.path(percentEncoded: false))
    try database.backup(to: destination)
    try destination.close()
    return url
  }
}
