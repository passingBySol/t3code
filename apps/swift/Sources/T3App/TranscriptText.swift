import AppKit
import SwiftUI
import T3Core

/// What a transcript text segment's look depends on besides its own data.
struct TranscriptStyle: Equatable {
  var laneWidth: CGFloat
  var zoom: CGFloat
  var theme: String

  func px(_ value: CGFloat) -> CGFloat { (value * zoom).rounded() }

  func font(_ size: CGFloat, weight: NSFont.Weight = .regular, mono: Bool = false) -> NSFont {
    mono
      ? .monospacedSystemFont(ofSize: size * zoom, weight: weight)
      : .systemFont(ofSize: size * zoom, weight: weight)
  }
}

/// A context menu item on a transcript segment.
struct TranscriptMenuItem {
  let title: String
  let run: () -> Void
}

/// Builds one segment's attributed text. Action links get the `t3doc` scheme
/// and a key into `links`; the document runs them on click.
@MainActor struct TranscriptTextBuilder {
  let style: TranscriptStyle
  let id: String
  private(set) var text = NSMutableAttributedString()
  private(set) var links: [String: () -> Void] = [:]

  init(style: TranscriptStyle, id: String) {
    self.style = style
    self.id = id
  }

  static let scheme = "t3doc"

  var body: NSFont { style.font(14) }
  var foreground: NSColor { NSColor(Theme.foreground) }
  var muted: NSColor { NSColor(Theme.mutedForeground) }

  func paragraph(lineSpacing: CGFloat = 0, _ change: (NSMutableParagraphStyle) -> Void = { _ in }) -> NSParagraphStyle {
    let style = NSMutableParagraphStyle()
    style.lineSpacing = lineSpacing
    change(style)
    return style
  }

  mutating func link(_ action: @escaping () -> Void) -> URL {
    let key = "\(links.count)"
    links[key] = action
    let segment = id.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? id
    return URL(string: "\(Self.scheme)://link/\(segment)/\(key)")!
  }

  /// Appends one paragraph; `content` must not end with a newline.
  mutating func append(_ content: NSAttributedString, _ paragraph: NSParagraphStyle) {
    let start = text.length
    text.append(content)
    text.append(NSAttributedString(string: "\n", attributes: [.font: style.font(1)]))
    text.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: start, length: text.length - start))
  }

  mutating func append(_ string: String, font: NSFont, color: NSColor, _ paragraph: NSParagraphStyle) {
    append(NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: color]), paragraph)
  }

  /// Empty space of exactly `height`, selectable as a blank line.
  mutating func space(_ height: CGFloat) {
    guard height > 0 else { return }
    let paragraph = NSMutableParagraphStyle()
    paragraph.minimumLineHeight = height
    paragraph.maximumLineHeight = height
    text.append(NSAttributedString(string: "\n", attributes: [.font: style.font(1), .paragraphStyle: paragraph]))
  }

  // MARK: Inline

  /// Converts inline Markdown (or highlighted code) to AppKit attributes.
  func inline(_ value: AttributedString, font: NSFont, color: NSColor) -> NSMutableAttributedString {
    let result = NSMutableAttributedString()
    for run in value.runs {
      var runFont = font
      var attributes: [NSAttributedString.Key: Any] = [:]
      if let intent = run.inlinePresentationIntent {
        if intent.contains(.code) {
          runFont = .monospacedSystemFont(ofSize: font.pointSize * 0.9, weight: .regular)
        }
        if intent.contains(.stronglyEmphasized) { runFont = NSFontManager.shared.convert(runFont, toHaveTrait: .boldFontMask) }
        if intent.contains(.emphasized) { runFont = NSFontManager.shared.convert(runFont, toHaveTrait: .italicFontMask) }
        if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
      }
      attributes[.font] = runFont
      if let link = run.link {
        attributes[.link] = link
        attributes[.foregroundColor] = NSColor(Theme.primary)
      } else if let tint = run[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] {
        attributes[.foregroundColor] = NSColor(tint)
      } else {
        attributes[.foregroundColor] = color
      }
      result.append(NSAttributedString(string: String(value[run.range].characters), attributes: attributes))
    }
    return result
  }

  // MARK: Markdown

  /// MarkdownView's `.chat-markdown` look: 14px at relaxed leading, 80%
  /// foreground, 10px between blocks.
  mutating func markdown(_ source: String) {
    let color = foreground.withAlphaComponent(0.8)
    let gap = style.px(10)
    let leading = style.px(5)
    for (index, block) in MarkdownCache.blocks(source).enumerated() {
      if index > 0 { space(gap) }
      switch block {
      case .heading(let level, let value):
        let size: CGFloat = level == 1 ? 20 : level == 2 ? 18 : level == 3 ? 16 : 14
        if index > 0 { space(style.px(6)) }
        append(
          inline(MarkdownCache.inline(value), font: style.font(size, weight: .semibold), color: level == 6 ? muted : foreground),
          paragraph(lineSpacing: leading))
      case .paragraph(let value):
        append(inline(MarkdownCache.inline(value), font: body, color: color), paragraph(lineSpacing: leading))
      case .listItem(let marker, let indent, let value):
        let start = style.px(CGFloat(indent) * 20)
        let bullet =
          marker == "[x]" ? "☑" : marker == "[ ]" ? "☐" : indent > 0 && marker == "•" ? "◦" : marker
        let line = NSMutableAttributedString(string: bullet + "\t", attributes: [.font: body, .foregroundColor: color])
        line.append(inline(MarkdownCache.inline(value), font: body, color: color))
        append(
          line,
          paragraph(lineSpacing: leading) { paragraph in
            paragraph.firstLineHeadIndent = start
            paragraph.headIndent = start + style.px(20)
            paragraph.tabStops = [NSTextTab(textAlignment: .left, location: start + style.px(20))]
          })
      case .quote(let value):
        let block = DecoratedBlock(.leftBar(NSColor(Theme.border)))
        block.setWidth(style.px(12), type: .absoluteValueType, for: .padding, edge: .minX)
        append(
          inline(MarkdownCache.inline(value), font: body, color: muted),
          paragraph(lineSpacing: leading) { $0.textBlocks = [block] })
      case .code(let language, let code):
        self.code(code, language: language)
      case .table(let table):
        self.table(table)
      case .rule:
        let block = DecoratedBlock(.midLine(NSColor(Theme.border)))
        append(NSAttributedString(string: " ", attributes: [.font: style.font(4)]), paragraph { $0.textBlocks = [block] })
      }
    }
  }

  /// MarkdownCodeBlock: a language header with a copy link over wrapped,
  /// highlighted code on the accent surface.
  mutating func code(_ code: String, language: String) {
    let block = DecoratedBlock(
      .box(fill: NSColor(Theme.accent), stroke: NSColor(Theme.border).withAlphaComponent(0.7), radius: style.px(8)))
    block.setWidth(style.px(12), type: .absoluteValueType, for: .padding, edge: .minX)
    block.setWidth(style.px(12), type: .absoluteValueType, for: .padding, edge: .maxX)
    block.setWidth(style.px(4), type: .absoluteValueType, for: .padding, edge: .minY)
    block.setWidth(style.px(10), type: .absoluteValueType, for: .padding, edge: .maxY)
    let small = style.font(11, mono: true)
    let header = NSMutableAttributedString(
      string: (language.isEmpty ? "text" : language) + "\t",
      attributes: [.font: small, .foregroundColor: foreground.withAlphaComponent(0.72)])
    let copy = link {
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(code, forType: .string)
    }
    header.append(
      NSAttributedString(
        string: "Copy", attributes: [.font: style.font(11), .foregroundColor: foreground.withAlphaComponent(0.72), .link: copy]))
    let right = max(0, style.laneWidth - style.px(26))
    append(
      header,
      paragraph { paragraph in
        paragraph.textBlocks = [block]
        paragraph.tabStops = [NSTextTab(textAlignment: .right, location: right)]
        paragraph.paragraphSpacing = style.px(4)
      })
    let highlighted = inline(MarkdownCache.code(code, language: language), font: style.font(12, mono: true), color: foreground)
    append(highlighted, paragraph(lineSpacing: style.px(3)) { $0.textBlocks = [block] })
  }

  /// MarkdownTableView: 12px cells, semibold header, a rule under each row.
  /// A table too wide for the lane wraps its cells instead of scrolling.
  mutating func table(_ table: MarkdownBlock.Table) {
    let grid = NSTextTable()
    grid.numberOfColumns = table.header.count
    grid.layoutAlgorithm = .automaticLayoutAlgorithm
    grid.collapsesBorders = true
    grid.setContentWidth(100, type: .percentageValueType)
    let font = style.font(12)
    let rule = NSColor(Theme.border).withAlphaComponent(0.6)
    let rows = [table.header] + table.rows
    for (row, cells) in rows.enumerated() {
      for column in 0..<grid.numberOfColumns {
        let cell = NSTextTableBlock(table: grid, startingRow: row, rowSpan: 1, startingColumn: column, columnSpan: 1)
        cell.setWidth(style.px(12), type: .absoluteValueType, for: .padding, edge: .minX)
        cell.setWidth(style.px(12), type: .absoluteValueType, for: .padding, edge: .maxX)
        cell.setWidth(style.px(row == 0 ? 9 : 7), type: .absoluteValueType, for: .padding, edge: .minY)
        cell.setWidth(style.px(row == 0 ? 9 : 7), type: .absoluteValueType, for: .padding, edge: .maxY)
        cell.setWidth(1, type: .absoluteValueType, for: .border, edge: .maxY)
        cell.setBorderColor(rule, for: .maxY)
        let value = column < cells.count ? cells[column] : ""
        let alignment = column < table.alignments.count ? table.alignments[column] : .leading
        append(
          inline(
            MarkdownCache.inline(value), font: row == 0 ? style.font(12, weight: .semibold) : font,
            color: row == 0 ? foreground : foreground.withAlphaComponent(0.8)),
          paragraph(lineSpacing: style.px(2)) { paragraph in
            paragraph.textBlocks = [cell]
            paragraph.alignment = alignment == .center ? .center : alignment == .trailing ? .right : .left
          })
      }
    }
  }

  // MARK: Rows

  /// The web's user bubble: right-aligned, at most 80% of the content width,
  /// as wide as its longest line.
  /// A user message; each `[Assistant quote](…)` in it shows as a chip that opens the quoted message.
  mutating func bubble(_ value: String, cite: ((AssistantCitation) -> Void)? = nil) {
    let font = body
    let pad = style.px(12)
    let widest = min(Theme.chatContentMaxWidth * 0.8, style.laneWidth) - 2 * pad
    let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: foreground]
    let content = NSMutableAttributedString()
    for part in AssistantCitation.parts(of: value) {
      switch part {
      case .text(let text):
        content.append(NSAttributedString(string: text, attributes: attributes))
      case .citation(let citation):
        var chip: [NSAttributedString.Key: Any] = [
          .font: style.font(12, weight: .medium), .foregroundColor: muted,
          .backgroundColor: muted.withAlphaComponent(0.12), .toolTip: citation.text,
        ]
        if let cite { chip[.link] = link { cite(citation) } }
        content.append(NSAttributedString(string: "\u{00A0}❝\u{00A0}\(citation.label)\u{00A0}", attributes: chip))
      }
    }
    let natural = content
      .boundingRect(with: CGSize(width: max(widest, 1), height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin])
      .width.rounded(.up) + 1
    let width = min(natural, widest)
    let block = DecoratedBlock(.box(fill: NSColor(Theme.accent), stroke: nil, radius: style.px(16)))
    block.setValue(width, type: .absoluteValueType, for: .width)
    for edge in [NSRectEdge.minX, .maxX, .minY, .maxY] {
      block.setWidth(pad, type: .absoluteValueType, for: .padding, edge: edge)
    }
    block.setWidth(max(0, style.laneWidth - width - 2 * pad), type: .absoluteValueType, for: .margin, edge: .minX)
    append(content, paragraph(lineSpacing: style.px(5)) { $0.textBlocks = [block] })
  }

  /// A small right-aligned caption line, as over a user bubble.
  mutating func caption(_ value: String, action: (() -> Void)? = nil) {
    var attributes: [NSAttributedString.Key: Any] = [.font: style.font(11), .foregroundColor: muted.withAlphaComponent(0.8)]
    if let action { attributes[.link] = link(action) }
    append(NSAttributedString(string: value, attributes: attributes), paragraph { $0.alignment = .right })
  }

  /// TurnFoldRow: "Worked for 28s ›" over a hairline.
  mutating func fold(_ label: String, expanded: Bool, toggle: @escaping () -> Void) {
    let block = DecoratedBlock(.bottomLine(NSColor(Theme.border).withAlphaComponent(0.6)))
    block.setWidth(style.px(4), type: .absoluteValueType, for: .padding, edge: .minY)
    block.setWidth(style.px(8), type: .absoluteValueType, for: .padding, edge: .maxY)
    block.setWidth(style.px(4), type: .absoluteValueType, for: .padding, edge: .minX)
    let target = link(toggle)
    append(
      NSAttributedString(
        string: label + (expanded ? "  ⌄" : "  ›"),
        attributes: [.font: style.font(14), .foregroundColor: muted, .link: target]),
      paragraph { $0.textBlocks = [block] })
  }

  /// A tool, notice or changed-files line: a mono title over a small body.
  /// With `open`, the title is a link.
  mutating func notice(title: String, body detail: String, open: (() -> Void)? = nil) {
    let line = NSMutableAttributedString(
      string: title, attributes: [.font: style.font(12, mono: true), .foregroundColor: muted])
    if let open { line.addAttribute(.link, value: link(open), range: NSRange(location: 0, length: line.length)) }
    append(line, paragraph(lineSpacing: style.px(2)))
    if !detail.isEmpty { append(detail, font: style.font(13), color: muted, paragraph(lineSpacing: style.px(2))) }
  }

  /// TranscriptRow `.todo`: a titled card on the muted surface.
  mutating func card(title: String, body detail: String) {
    let block = DecoratedBlock(.box(fill: NSColor(Theme.muted), stroke: NSColor(Theme.border), radius: Theme.radius))
    for edge in [NSRectEdge.minX, .maxX, .minY, .maxY] {
      block.setWidth(style.px(10), type: .absoluteValueType, for: .padding, edge: edge)
    }
    append(title, font: style.font(13, weight: .medium), color: foreground, paragraph { $0.textBlocks = [block] })
    append(
      detail, font: style.font(13), color: foreground.withAlphaComponent(0.8),
      paragraph(lineSpacing: style.px(2)) { $0.textBlocks = [block] })
  }
}

/// A text block that draws its own background: a rounded box, a bar down its
/// left edge (quotes), a hairline under it (folds) or through it (rules).
final class DecoratedBlock: NSTextBlock {
  enum Decoration {
    case box(fill: NSColor?, stroke: NSColor?, radius: CGFloat)
    case leftBar(NSColor)
    case bottomLine(NSColor)
    case midLine(NSColor)
  }

  let decoration: Decoration

  init(_ decoration: Decoration) {
    self.decoration = decoration
    super.init()
    // Without a width, TextKit 1 drops a block that spans several paragraphs.
    setValue(100, type: .percentageValueType, for: .width)
  }

  @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

  override func drawBackground(
    withFrame frameRect: NSRect, in controlView: NSView, characterRange: NSRange, layoutManager: NSLayoutManager
  ) {
    let frame = NSRect(
      x: frameRect.minX + width(for: .margin, edge: .minX), y: frameRect.minY + width(for: .margin, edge: .minY),
      width: frameRect.width - width(for: .margin, edge: .minX) - width(for: .margin, edge: .maxX),
      height: frameRect.height - width(for: .margin, edge: .minY) - width(for: .margin, edge: .maxY))
    switch decoration {
    case .box(let fill, let stroke, let radius):
      let path = NSBezierPath(roundedRect: frame.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
      if let fill { fill.setFill(); path.fill() }
      if let stroke { stroke.setStroke(); path.lineWidth = 1; path.stroke() }
    case .leftBar(let color):
      color.setFill()
      NSRect(x: frame.minX, y: frame.minY, width: 2, height: frame.height).fill()
    case .bottomLine(let color):
      color.setFill()
      NSRect(x: frame.minX, y: frame.maxY - 1, width: frame.width, height: 1).fill()
    case .midLine(let color):
      color.setFill()
      NSRect(x: frame.minX, y: frame.midY.rounded(), width: frame.width, height: 1).fill()
    }
  }
}
