import SwiftUI
import T3Core

/// Parsed blocks by message text. Rows re-render when scrolled back into a
/// lazy stack or when another row streams; only changed text is re-parsed.
@MainActor enum MarkdownCache {
  // Swift dictionaries, not NSCache: bridging a Swift string to an NSString key
  // hashes and compares it a character at a time through a callback, which
  // dominated zoom (every row re-renders) on long replies. Swift compares a
  // string to itself by storage identity, so a row's repeat lookup is cheap.
  private static var cache: [String: [MarkdownBlock]] = [:]
  private static var inlineCache: [String: AttributedString] = [:]

  private static var codeCache: [String: (language: String, value: AttributedString)] = [:]

  static func inline(_ text: String) -> AttributedString {
    if let hit = inlineCache[text] { return hit }
    var value =
      (try? AttributedString(
        markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
      ?? AttributedString(text)
    // `Text` draws no inline images; their alt text links to the image instead.
    for (url, range) in value.runs[\.imageURL] {
      if let url { value[range].link = url }
    }
    if inlineCache.count >= 10_000 { inlineCache.removeAll(keepingCapacity: true) }
    inlineCache[text] = value
    return value
  }

  /// Highlighted once per distinct code text; a streaming reply re-highlights
  /// only its growing last block, since finished blocks keep their text.
  static func code(_ text: String, language: String) -> AttributedString {
    if let hit = codeCache[text], hit.language == language { return hit.value }
    let value = SyntaxColors.attributed(text, language: language)
    if codeCache.count >= 500 { codeCache.removeAll(keepingCapacity: true) }
    codeCache[text] = (language, value)
    return value
  }

  /// Recent parses of growing (streaming) texts, newest last.
  private static var recent: [(text: String, checkpoint: MarkdownBlock.Checkpoint)] = []

  static func blocks(_ text: String) -> [MarkdownBlock] {
    if let hit = cache[text] { return hit }
    let resume = recent.last { entry in
      entry.checkpoint.utf8Offset <= text.utf8.count
        && text.utf8.starts(with: entry.text.utf8.prefix(entry.checkpoint.utf8Offset))
    }?.checkpoint
    let (blocks, checkpoint) = MarkdownBlock.parse(text, resume: resume)
    if cache.count >= 2_000 { cache.removeAll(keepingCapacity: true) }
    cache[text] = blocks
    recent.removeAll { text.utf8.starts(with: $0.text.utf8) }
    recent.append((text, checkpoint))
    if recent.count > 8 { recent.removeFirst() }
    return blocks
  }
}

/// `.chat-markdown`: text-sm (14px) at leading-relaxed, foreground at 80%,
/// 0.65rem between blocks, semibold headings at 1.25/1.125/1rem.
struct MarkdownView: View {
  let text: String
  var font = Font.scaled(14)
  @Environment(\.findMark) private var findMark

  var body: some View {
    VStack(alignment: .leading, spacing: Zoom.px(10)) {
      ForEach(Array(MarkdownCache.blocks(text).enumerated()), id: \.offset) { _, block in
        switch block {
        case .heading(let level, let text):
          Text(inline(text))
            .font(.scaled(level == 1 ? 20 : level == 2 ? 18 : level == 3 ? 16 : 14, weight: .semibold))
            .foregroundStyle(level == 6 ? Theme.mutedForeground : Theme.foreground)
            .padding(.top, Zoom.px(6))
        case .paragraph(let text):
          Text(inline(text))
        case .listItem(let marker, let indent, let text):
          HStack(alignment: .firstTextBaseline, spacing: 0) {
            Group {
              if marker == "[ ]" || marker == "[x]" {
                Image(systemName: marker == "[x]" ? "checkmark.square.fill" : "square")
                  .foregroundStyle(marker == "[x]" ? Theme.primary : Theme.mutedForeground)
                  .accessibilityLabel(marker == "[x]" ? "Done" : "Not done")
              } else {
                Text(indent > 0 && marker == "•" ? "◦" : marker)
              }
            }
            .frame(width: Zoom.px(20), alignment: .leading)
            Text(inline(text))
          }
          .padding(.leading, CGFloat(indent) * 20)
        case .quote(let text):
          Text(inline(text)).foregroundStyle(Theme.mutedForeground)
            .padding(.leading, Zoom.px(12))
            .overlay(alignment: .leading) { Rectangle().fill(Theme.border).frame(width: 2) }
        case .code(let language, let text):
          MarkdownCodeBlock(language: language, code: text)
        case .table(let table):
          MarkdownTableView(table: table)
        case .rule:
          Rectangle().fill(Theme.border).frame(height: 1)
        }
      }
    }
    .font(font)
    .lineSpacing(Zoom.px(5))
    .foregroundStyle(Theme.foreground.opacity(0.8))
    .selectableInTranscript()
  }

  private func inline(_ text: String) -> AttributedString { Self.inline(text, marking: findMark) }

  static func inline(_ text: String, marking mark: FindMark? = nil) -> AttributedString {
    let value = MarkdownCache.inline(text)
    return mark?.highlighting(value) ?? value
  }
}


extension EnvironmentValues {
  /// Each selectable text is a native overlay view, and with the window in
  /// front AppKit re-walks all of them on every scrolled frame. The transcript
  /// turns selection on only for the row under the pointer.
  @Entry var transcriptSelectable = true
  /// Whether the pointer is over this transcript row; outside the transcript, always.
  @Entry var transcriptRowHovered = true
}

/// A tooltip registered only while the pointer is over the row. Every view
/// with a tooltip costs AppKit a synchronous WindowServer query on each
/// scrolled frame, and a tooltip only shows under the pointer anyway.
private struct RowHelp: ViewModifier {
  @Environment(\.transcriptRowHovered) private var hovered
  let text: String
  func body(content: Content) -> some View {
    if hovered { content.help(text) } else { content }
  }
}

extension View {
  func rowHelp(_ text: String) -> some View { modifier(RowHelp(text: text)) }
}

private struct SelectableInTranscript: ViewModifier {
  @Environment(\.transcriptSelectable) private var selectable
  func body(content: Content) -> some View {
    if selectable { content.textSelection(.enabled) } else { content }
  }
}

extension View {
  func selectableInTranscript() -> some View { modifier(SelectableInTranscript()) }
}
