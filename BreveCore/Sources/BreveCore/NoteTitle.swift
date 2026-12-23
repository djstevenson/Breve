import Foundation

/// The longest title stored for a note, in characters.
public let maximumTitleLength = 200

/// Derives a note's title from its Markdown body: the first non-blank line, with any
/// ATX heading marker (`#` to `######` followed by whitespace) removed, emphasis markers
/// wrapping the whole line (`**Title**`) removed, and backslash escapes (`\#`) resolved.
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
    // A line that is entirely bold/italic/struck through, e.g. "**Title**" or "***Title***".
    while let match = text.wholeMatch(of: /(\*{1,3}|_{1,3}|~~)(.*\S.*?)\1/),
      !match.output.2.contains(match.output.1)  // not "**a** and **b**"
    {
      text = String(match.output.2).trimmingCharacters(in: .whitespaces)
    }
    // Markdown backslash escapes, e.g. "\# not a heading" → "# not a heading".
    text = text.replacing(/\\([!-\/:-@\[-`{-~])/) { String($0.output.1) }
    if !text.isEmpty {
      return String(text.prefix(maximumTitleLength))
    }
  }
  return ""
}
