import Foundation

/// Block-level markdown for assistant messages. Foundation's parser only
/// renders inline styles in `Text`, so blocks are split here and each block's
/// inline markdown goes through `AttributedString`.
public enum MarkdownBlock: Equatable, Sendable {
  case heading(level: Int, text: String)
  case paragraph(String)
  case listItem(marker: String, indent: Int, text: String)
  case quote(String)
  case code(String)

  /// Blocks before a blank line outside a code fence never change when text
  /// is appended, so a parse can resume there.
  public struct Checkpoint: Sendable {
    public let utf8Offset: Int
    public let blocks: [MarkdownBlock]
  }

  public static func parse(_ source: String) -> [MarkdownBlock] { parse(source, resume: nil).blocks }

  public static func parse(_ source: String, resume: Checkpoint?) -> (blocks: [MarkdownBlock], checkpoint: Checkpoint) {
    var blocks = resume?.blocks ?? []
    var checkpoint = resume ?? Checkpoint(utf8Offset: 0, blocks: [])
    var paragraph: [Substring] = []
    var code: [Substring]?

    func flush() {
      if !paragraph.isEmpty { blocks.append(.paragraph(paragraph.joined(separator: "\n"))) }
      paragraph = []
    }

    let start = source.utf8.index(source.utf8.startIndex, offsetBy: checkpoint.utf8Offset)
    var lineStart = start
    while true {
      let lineEnd = source[lineStart...].firstIndex(of: "\n") ?? source.endIndex
      let line = source[lineStart..<lineEnd]
      let next = lineEnd == source.endIndex ? nil : source.index(after: lineEnd)
      let trimmed = line.drop(while: { $0 == " " })
      if trimmed.hasPrefix("```") {
        if let lines = code {
          blocks.append(.code(lines.joined(separator: "\n")))
          code = nil
        } else {
          flush()
          code = []
        }
      } else if code != nil {
        code!.append(line)
      } else if trimmed.isEmpty {
        flush()
        if let next {
          checkpoint = Checkpoint(utf8Offset: source.utf8.distance(from: source.startIndex, to: next), blocks: blocks)
        }
      } else {
        let indent = (line.count - trimmed.count) / 2
        if let level = heading(trimmed) {
          flush()
          blocks.append(.heading(level: level, text: String(trimmed.dropFirst(level + 1))))
        } else if let (marker, text) = listItem(trimmed) {
          flush()
          blocks.append(.listItem(marker: marker, indent: indent, text: text))
        } else if trimmed.hasPrefix(">") {
          flush()
          blocks.append(.quote(String(trimmed.dropFirst().drop(while: { $0 == " " }))))
        } else {
          // CommonMark drops a paragraph line's leading spaces; kept, every
          // line an agent indents by accident would render indented.
          paragraph.append(trimmed)
        }
      }
      guard let next else { break }
      lineStart = next
    }
    if let lines = code { blocks.append(.code(lines.joined(separator: "\n"))) }
    flush()
    return (blocks, checkpoint)
  }

  private static func heading(_ line: Substring) -> Int? {
    let hashes = line.prefix(while: { $0 == "#" }).count
    guard (1...6).contains(hashes), line.dropFirst(hashes).first == " " else { return nil }
    return hashes
  }

  private static func listItem(_ line: Substring) -> (String, String)? {
    if let first = line.first, "-*+".contains(first), line.dropFirst().first == " " {
      return ("•", String(line.dropFirst(2).drop(while: { $0 == " " })))
    }
    let digits = line.prefix(while: \.isNumber)
    guard !digits.isEmpty, digits.count < 4 else { return nil }
    let rest = line.dropFirst(digits.count)
    guard rest.hasPrefix(". ") || rest.hasPrefix(") ") else { return nil }
    return ("\(digits).", String(rest.dropFirst(2).drop(while: { $0 == " " })))
  }
}

