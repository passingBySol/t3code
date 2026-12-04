import SwiftUI
import T3Core

/// Parsed blocks by message text. Rows re-render when scrolled back into a
/// lazy stack or when another row streams; only changed text is re-parsed.
@MainActor enum MarkdownCache {
  private final class Entry { let blocks: [MarkdownBlock]; init(_ blocks: [MarkdownBlock]) { self.blocks = blocks } }
  private static let cache: NSCache<NSString, Entry> = {
    let cache = NSCache<NSString, Entry>()
    cache.countLimit = 2_000
    return cache
  }()

  private final class Inline { let value: AttributedString; init(_ value: AttributedString) { self.value = value } }
  private static let inlineCache: NSCache<NSString, Inline> = {
    let cache = NSCache<NSString, Inline>()
    cache.countLimit = 10_000
    return cache
  }()

  static func inline(_ text: String) -> AttributedString {
    if let hit = inlineCache.object(forKey: text as NSString) { return hit.value }
    let value =
      (try? AttributedString(
        markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
      ?? AttributedString(text)
    inlineCache.setObject(Inline(value), forKey: text as NSString)
    return value
  }

  /// Recent parses of growing (streaming) texts, newest last.
  private static var recent: [(text: String, checkpoint: MarkdownBlock.Checkpoint)] = []

  static func blocks(_ text: String) -> [MarkdownBlock] {
    if let hit = cache.object(forKey: text as NSString) { return hit.blocks }
    let resume = recent.last { entry in
      entry.checkpoint.utf8Offset <= text.utf8.count
        && text.utf8.starts(with: entry.text.utf8.prefix(entry.checkpoint.utf8Offset))
    }?.checkpoint
    let (blocks, checkpoint) = MarkdownBlock.parse(text, resume: resume)
    cache.setObject(Entry(blocks), forKey: text as NSString)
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

  var body: some View {
    VStack(alignment: .leading, spacing: Zoom.px(10)) {
      ForEach(Array(MarkdownCache.blocks(text).enumerated()), id: \.offset) { _, block in
        switch block {
        case .heading(let level, let text):
          Text(Self.inline(text))
            .font(.scaled(level == 1 ? 20 : level == 2 ? 18 : level == 3 ? 16 : 14, weight: .semibold))
            .foregroundStyle(Theme.foreground)
            .padding(.top, Zoom.px(6))
        case .paragraph(let text):
          Text(Self.inline(text))
        case .listItem(let marker, let indent, let text):
          HStack(alignment: .firstTextBaseline, spacing: 0) {
            Text(indent > 0 && marker == "•" ? "◦" : marker).frame(width: Zoom.px(20), alignment: .leading)
            Text(Self.inline(text))
          }
          .padding(.leading, CGFloat(indent) * 20)
        case .quote(let text):
          Text(Self.inline(text)).foregroundStyle(Theme.mutedForeground)
            .padding(.leading, Zoom.px(12))
            .overlay(alignment: .leading) { Rectangle().fill(Theme.border).frame(width: 2) }
        case .code(let text):
          Text(text).font(Theme.Text.mono).lineSpacing(Zoom.px(3))
            .padding(.horizontal, Zoom.px(12)).padding(.vertical, Zoom.px(10))
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.accent, in: RoundedRectangle(cornerRadius: Zoom.px(8)))
            .overlay { RoundedRectangle(cornerRadius: Zoom.px(8)).strokeBorder(Theme.border.opacity(0.7)) }
        }
      }
    }
    .font(font)
    .lineSpacing(Zoom.px(5))
    .foregroundStyle(Theme.foreground.opacity(0.8))
    .selectableInTranscript()
  }

  static func inline(_ text: String) -> AttributedString { MarkdownCache.inline(text) }
}


extension EnvironmentValues {
  /// Each selectable text is a native overlay view, and with the window in
  /// front AppKit re-walks all of them on every scrolled frame. The transcript
  /// turns selection on only for the row under the pointer.
  @Entry var transcriptSelectable = true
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
