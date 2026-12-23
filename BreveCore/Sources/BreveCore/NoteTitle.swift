import Foundation

/// The longest title stored for a note, in characters.
public let maximumTitleLength = 200

/// Derives a note's title from its Markdown body: the first non-blank line, with any
/// ATX heading marker (`#` to `######` followed by whitespace) removed.
///
/// Returns an empty string for a blank note; the UI shows that as "Untitled".
public func deriveTitle(from body: String) -> String {
  for line in body.split(whereSeparator: \.isNewline) {
    var text = line.trimmingCharacters(in: .whitespaces)
    if text.wholeMatch(of: /#{1,6}/) != nil {
      // A heading marker with no text, e.g. a heading still being typed.
      continue
    }
    text = text.replacing(/^#{1,6}\s+/, with: "", maxReplacements: 1)
    text = text.trimmingCharacters(in: .whitespaces)
    if !text.isEmpty {
      return String(text.prefix(maximumTitleLength))
    }
  }
  return ""
}
