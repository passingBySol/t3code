import Foundation

/// The timeline minimap's geometry and navigation rules
/// (MessagesTimeline.logic.ts `resolveTimelineMinimap*`, timelineMinimapItems.ts).
/// Lengths are CSS pixels.
public enum PromptRail {
  public static let itemSpacing = 8.0
  public static let minItems = 2
  static let persistentGutter = 48.0
  static let hitStripLeft = 12.0
  static let hitStripMaxWidth = 40.0
  static let navigationReach = 14.0
  /// `22rem`: the strip widens to take the hover card while one is open.
  public static let expandedHitStripWidth = 352.0

  /// `min((count - 1) * 8px, 100vh - 18rem)`.
  public static func height(itemCount: Int, viewportHeight: Double) -> Double {
    min(max(1, Double(itemCount - 1) * itemSpacing), viewportHeight - 288)
  }

  /// Where item `index` sits along the rail, 0 at the top and 1 at the bottom.
  public static func topFraction(_ index: Int, itemCount: Int) -> Double {
    guard itemCount > 1 else { return 0 }
    return Double(max(0, min(index, itemCount - 1))) / Double(itemCount - 1)
  }

  public static func index(pointerY: Double, railTop: Double, railHeight: Double, itemCount: Int) -> Int? {
    guard itemCount > 0, railHeight > 0 else { return nil }
    if itemCount == 1 { return 0 }
    let progress = max(0, min(1, (pointerY - railTop) / railHeight))
    return max(0, min(itemCount - 1, Int((progress * Double(itemCount - 1)).rounded(.toNearestOrAwayFromZero))))
  }

  /// The first prompt in view, otherwise the prompt of the turn being read.
  /// `rowIndices` are the prompts' rows, ascending; the range is the visible rows.
  public static func currentIndex(visible: ClosedRange<Int>?, rowIndices: [Int]) -> Int? {
    guard let visible else { return nil }
    var preceding: Int?
    for (index, row) in rowIndices.enumerated() {
      if row >= visible.lowerBound { return row <= visible.upperBound ? index : preceding }
      preceding = index
    }
    return preceding
  }

  static func sideGutter(viewportWidth: Double, contentWidth: Double) -> Double {
    guard viewportWidth.isFinite, viewportWidth > 0, contentWidth.isFinite else { return 0 }
    return max(0, (viewportWidth - min(viewportWidth, contentWidth)) / 2)
  }

  /// Wide enough margins keep the rail visible; otherwise it shows on hover.
  public static func hasPersistentGutter(viewportWidth: Double, contentWidth: Double) -> Bool {
    sideGutter(viewportWidth: viewportWidth, contentWidth: contentWidth) >= persistentGutter
  }

  public static func hitStripWidth(viewportWidth: Double, contentWidth: Double) -> Double {
    max(0, min(hitStripMaxWidth, sideGutter(viewportWidth: viewportWidth, contentWidth: contentWidth).rounded(.down) - hitStripLeft))
  }

  public static func navigationInteractive(hitStripWidth: Double) -> Bool { hitStripWidth >= navigationReach }

  /// The tick's length as a fraction of its full 24px, by distance from the hovered tick.
  public static func tickScale(distanceFromActive distance: Int?) -> Double {
    switch distance {
    case 0: 1
    case 1: 0.667
    case 2: 0.417
    default: 0.333
    }
  }

  /// `compactMinimapPreview`: whitespace runs become one space; empty is nil.
  public static func compact(_ text: String?) -> String? {
    let compact = (text ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
    return compact.isEmpty ? nil : compact
  }

  /// The reply's text without markdown syntax, for the three-line preview.
  /// Parsing stops at 1,500 characters, as on the web, so a long reply streaming
  /// in costs the same each time.
  public static func replyPreview(_ markdown: String?) -> String? {
    guard let markdown else { return nil }
    let text = MarkdownBlock.parse(String(markdown.prefix(1_500))).map { block -> String in
      switch block {
      case .code(let code): return code
      case .heading(_, let text), .paragraph(let text), .listItem(_, _, let text), .quote(let text):
        let inline = try? AttributedString(
          markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace, failurePolicy: .returnPartiallyParsedIfPossible))
        return inline.map { String($0.characters) } ?? text
      }
    }
    return compact(text.joined(separator: " "))
  }
}
