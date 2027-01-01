import Foundation

/// Settling a pushed record that was based on an older version than the server has.
/// Newest wins (by `changedAt`); for notes, the server keeps the losing text as a revision.
public enum Conflict {
  public enum Winner: Hashable, Sendable {
    case incoming
    case stored
  }

  /// The newer change wins. On an exact tie the stored record stays, so replaying a push can't
  /// change the outcome.
  public static func winner(incoming: SyncRecord, stored: SyncRecord) -> Winner {
    incoming.changedAt > stored.changedAt ? .incoming : .stored
  }

  /// Whether two records hold the same change, ignoring `seq`: a push that's retried after a
  /// dropped connection, which the server treats as already applied.
  public static func isSame(_ a: SyncRecord, _ b: SyncRecord) -> Bool {
    var a = a
    var b = b
    a.seq = nil
    b.seq = nil
    return a == b
  }
}
