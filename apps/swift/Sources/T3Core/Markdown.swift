import Foundation

/// Block-level markdown for assistant messages. Foundation's parser only
/// renders inline styles in `Text`, so blocks are split here and each block's
/// inline markdown goes through `AttributedString`.
public enum MarkdownBlock: Equatable, Sendable {
  case heading(level: Int, text: String)
  case paragraph(String)
  /// `marker` is `•`, `1.`, or `[ ]` / `[x]` for a GFM task item.
  case listItem(marker: String, indent: Int, text: String)
  case quote(String)
  /// `language` is the fence info string's first word, lowercased, or empty.
  case code(language: String, text: String)
  case table(Table)
  case rule

  public struct Table: Equatable, Sendable {
    public enum Alignment: Sendable { case leading, center, trailing }
    public var alignments: [Alignment]
    public var header: [String]
    /// Every row has one cell per header cell.
    public var rows: [[String]]

    public init(alignments: [Alignment], header: [String], rows: [[String]]) {
      self.alignments = alignments
      self.header = header
      self.rows = rows
    }
  }

  /// Blocks before a blank line outside a code fence never change when text
  /// is appended, so a parse can resume there.
  public struct Checkpoint: Sendable {
    public let utf8Offset: Int
    public let blocks: [MarkdownBlock]
  }

  private struct Fence {
    let marker: Character
    let length: Int
    let indent: Int
    let language: String
    var lines: [Substring] = []
  }

  public static func parse(_ source: String) -> [MarkdownBlock] { parse(source, resume: nil).blocks }

  public static func parse(_ source: String, resume: Checkpoint?) -> (blocks: [MarkdownBlock], checkpoint: Checkpoint) {
    var blocks = resume?.blocks ?? []
    var checkpoint = resume ?? Checkpoint(utf8Offset: 0, blocks: [])
    var paragraph: [Substring] = []
    var quote: [Substring] = []
    var table: Table?
    var fence: Fence?
    // A plain line right after a list item continues it (CommonMark laziness).
    var listOpen = false

    func flush() {
      if !paragraph.isEmpty { blocks.append(.paragraph(paragraph.joined(separator: "\n"))) }
      if !quote.isEmpty { blocks.append(.quote(quote.joined(separator: "\n"))) }
      if let table { blocks.append(.table(table)) }
      paragraph = []
      quote = []
      table = nil
      listOpen = false
    }

    let start = source.utf8.index(source.utf8.startIndex, offsetBy: checkpoint.utf8Offset)
    var lineStart = start
    while true {
      let lineEnd = source[lineStart...].firstIndex(of: "\n") ?? source.endIndex
      let line = source[lineStart..<lineEnd]
      let next = lineEnd == source.endIndex ? nil : source.index(after: lineEnd)
      let trimmed = line.drop(while: { $0 == " " })
      let indent = line.count - trimmed.count

      if let open = fence {
        if closesFence(trimmed, open) {
          blocks.append(.code(language: open.language, text: open.lines.joined(separator: "\n")))
          fence = nil
        } else {
          fence!.lines.append(line.dropFirst(min(open.indent, indent)))
        }
      } else if let opened = openFence(trimmed, indent: indent) {
        flush()
        fence = opened
      } else if trimmed.isEmpty {
        flush()
        if let next {
          checkpoint = Checkpoint(utf8Offset: source.utf8.distance(from: source.startIndex, to: next), blocks: blocks)
        }
      } else if table != nil, trimmed.contains("|") {
        table!.rows.append(fitted(cells(trimmed), to: table!.header.count))
      } else if let header = paragraph.last, header.contains("|"), let alignments = delimiterRow(trimmed),
        cells(header).count == alignments.count
      {
        paragraph.removeLast()
        flush()
        table = Table(alignments: alignments, header: cells(header), rows: [])
      } else if !paragraph.isEmpty, let level = setextLevel(trimmed) {
        blocks.append(.heading(level: level, text: paragraph.joined(separator: "\n")))
        paragraph = []
      } else if isRule(trimmed) {
        flush()
        blocks.append(.rule)
      } else if let level = heading(trimmed) {
        flush()
        blocks.append(.heading(level: level, text: headingText(trimmed.dropFirst(level + 1))))
      } else if let (marker, text) = listItem(trimmed) {
        flush()
        blocks.append(.listItem(marker: marker, indent: indent / 2, text: text))
        listOpen = true
      } else if trimmed.hasPrefix(">") {
        if quote.isEmpty { flush() }
        quote.append(trimmed.dropFirst().drop(while: { $0 == " " }))
      } else if !quote.isEmpty {
        quote.append(trimmed)
      } else if listOpen, case .listItem(let marker, let level, let text) = blocks.last {
        blocks[blocks.count - 1] = .listItem(marker: marker, indent: level, text: text + "\n" + trimmed)
      } else {
        if table != nil { flush() }
        // CommonMark drops a paragraph line's leading spaces; kept, every
        // line an agent indents by accident would render indented.
        paragraph.append(trimmed)
      }
      guard let next else { break }
      lineStart = next
    }
    if let open = fence { blocks.append(.code(language: open.language, text: open.lines.joined(separator: "\n"))) }
    flush()
    return (blocks, checkpoint)
  }

  private static func openFence(_ line: Substring, indent: Int) -> Fence? {
    guard let marker = line.first, marker == "`" || marker == "~" else { return nil }
    let length = line.prefix(while: { $0 == marker }).count
    guard length >= 3 else { return nil }
    let info = line.dropFirst(length)
    if marker == "`", info.contains("`") { return nil }
    let language = info.split(separator: " ", maxSplits: 1).first.map { $0.lowercased() } ?? ""
    return Fence(marker: marker, length: length, indent: indent, language: language)
  }

  private static func closesFence(_ line: Substring, _ fence: Fence) -> Bool {
    let run = line.prefix(while: { $0 == fence.marker }).count
    return run >= fence.length && line.dropFirst(run).allSatisfy(\.isWhitespace)
  }

  private static func heading(_ line: Substring) -> Int? {
    let hashes = line.prefix(while: { $0 == "#" }).count
    guard (1...6).contains(hashes), line.dropFirst(hashes).first == " " else { return nil }
    return hashes
  }

  /// Drops an ATX heading's optional closing `#` sequence.
  private static func headingText(_ text: Substring) -> String {
    let body = text.trimmingCharacters(in: .whitespaces)
    let open = body.reversed().drop(while: { $0 == "#" })
    guard open.count < body.count, open.isEmpty || open.first == " " else { return body }
    return String(open.reversed()).trimmingCharacters(in: .whitespaces)
  }

  /// An underline of three or more `=` or `-`. CommonMark accepts one, but
  /// then a list streaming in (`-` before `- item`) would flash as a heading.
  private static func setextLevel(_ line: Substring) -> Int? {
    let body = line.trimmingCharacters(in: .whitespaces)
    guard body.count >= 3, let first = body.first, first == "=" || first == "-",
      body.allSatisfy({ $0 == first })
    else { return nil }
    return first == "=" ? 1 : 2
  }

  private static func isRule(_ line: Substring) -> Bool {
    guard let first = line.first, "-*_".contains(first) else { return false }
    var count = 0
    for character in line {
      if character == first { count += 1 } else if character != " " && character != "\t" { return false }
    }
    return count >= 3
  }

  private static func listItem(_ line: Substring) -> (String, String)? {
    if let first = line.first, "-*+".contains(first), line.dropFirst().first == " " {
      let text = line.dropFirst(2).drop(while: { $0 == " " })
      for (box, marker) in [("[ ]", "[ ]"), ("[x]", "[x]"), ("[X]", "[x]")] where text.hasPrefix(box) {
        let rest = text.dropFirst(3)
        if rest.isEmpty || rest.first == " " { return (marker, String(rest.drop(while: { $0 == " " }))) }
      }
      return ("•", String(text))
    }
    let digits = line.prefix(while: \.isNumber)
    guard !digits.isEmpty, digits.count < 4 else { return nil }
    let rest = line.dropFirst(digits.count)
    guard rest.hasPrefix(". ") || rest.hasPrefix(") ") else { return nil }
    return ("\(digits).", String(rest.dropFirst(2).drop(while: { $0 == " " })))
  }

  /// A GFM table row's cells: outer pipes dropped, `\|` kept as a literal pipe.
  private static func cells(_ line: Substring) -> [String] {
    var body = Substring(line.trimmingCharacters(in: .whitespaces))
    if body.hasPrefix("|") { body = body.dropFirst() }
    if body.hasSuffix("|") && !body.hasSuffix("\\|") { body = body.dropLast() }
    var cells: [String] = []
    var cell = ""
    var escaped = false
    for character in body {
      if escaped {
        cell.append(character == "|" ? "|" : "\\\(character)")
        escaped = false
      } else if character == "\\" {
        escaped = true
      } else if character == "|" {
        cells.append(cell.trimmingCharacters(in: .whitespaces))
        cell = ""
      } else {
        cell.append(character)
      }
    }
    if escaped { cell.append("\\") }
    cells.append(cell.trimmingCharacters(in: .whitespaces))
    return cells
  }

  private static func delimiterRow(_ line: Substring) -> [Table.Alignment]? {
    guard line.contains("-") else { return nil }
    var alignments: [Table.Alignment] = []
    for cell in cells(line) {
      let left = cell.hasPrefix(":"), right = cell.hasSuffix(":")
      let dashes = cell.dropFirst(left ? 1 : 0).dropLast(right && cell.count > 1 ? 1 : 0)
      guard !dashes.isEmpty, dashes.allSatisfy({ $0 == "-" }) else { return nil }
      alignments.append(left && right ? .center : right ? .trailing : .leading)
    }
    return alignments
  }

  private static func fitted(_ cells: [String], to count: Int) -> [String] {
    cells.count >= count ? Array(cells.prefix(count)) : cells + Array(repeating: "", count: count - cells.count)
  }
}
