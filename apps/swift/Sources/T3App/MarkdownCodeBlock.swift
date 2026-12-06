import AppKit
import SwiftUI
import T3Core

/// The web's `MarkdownCodeBlockFrame`: a language header with a copy button
/// over wrapped, highlighted code (the web wraps by default).
struct MarkdownCodeBlock: View {
  let language: String
  let code: String
  @State private var copied = false
  @Environment(\.findMark) private var findMark

  private var highlighted: AttributedString {
    let value = MarkdownCache.code(code, language: language)
    return findMark?.highlighting(value) ?? value
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: Zoom.px(4)) {
        Text(language.isEmpty ? "text" : language)
          .font(.scaled(11, design: .monospaced))
          .lineLimit(1)
        Spacer(minLength: 0)
        if copied { Text("Copied").font(.scaled(11)) }
        Button(copied ? "Copied" : "Copy code", systemImage: copied ? "checkmark" : "doc.on.doc", action: copy)
          .labelStyle(.iconOnly)
          .buttonStyle(.borderless)
          .font(.scaled(11))
          .frame(width: Zoom.px(22), height: Zoom.px(22))
          .rowHelp(copied ? "Copied" : "Copy code")
      }
      .foregroundStyle(Theme.foreground.opacity(0.72))
      .padding(.leading, Zoom.px(12))
      .padding(.trailing, Zoom.px(6))
      .padding(.top, Zoom.px(4))
      .textSelection(.disabled)

      Text(highlighted)
        .font(Theme.Text.mono)
        .lineSpacing(Zoom.px(3))
        .foregroundStyle(Theme.foreground)
        .padding(.horizontal, Zoom.px(12))
        .padding(.top, Zoom.px(2))
        .padding(.bottom, Zoom.px(10))
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    .background(Theme.accent, in: RoundedRectangle(cornerRadius: Zoom.px(8)))
    .overlay { RoundedRectangle(cornerRadius: Zoom.px(8)).strokeBorder(Theme.border.opacity(0.7)) }
    .task(id: copied) {
      guard copied else { return }
      try? await Task.sleep(for: .seconds(1.2))
      copied = false
    }
  }

  private func copy() {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(code, forType: .string)
    copied = true
  }
}

/// GitHub light/dark token colors, close to the web's Pierre themes. Dynamic
/// colors, so a cached highlight follows an appearance change.
enum SyntaxColors {
  private static let keyword = Theme.adaptive(light: 0xCF222E, dark: 0xFF7B72)
  private static let string = Theme.adaptive(light: 0x0A3069, dark: 0xA5D6FF)
  private static let comment = Theme.adaptive(light: 0x6E7781, dark: 0x8B949E)
  private static let constant = Theme.adaptive(light: 0x0550AE, dark: 0x79C0FF)
  private static let type = Theme.adaptive(light: 0x953800, dark: 0xFFA657)
  private static let function = Theme.adaptive(light: 0x8250DF, dark: 0xD2A8FF)
  private static let tag = Theme.adaptive(light: 0x116329, dark: 0x7EE787)
  private static let removed = Theme.adaptive(light: 0x82071E, dark: 0xFFA198)

  static func attributed(_ code: String, language: String) -> AttributedString {
    guard let spans = SyntaxHighlighter.highlight(code, language: language) else { return AttributedString(code) }
    let bytes = Array(code.utf8)
    var result = AttributedString()
    var start = 0
    for span in spans {
      var piece = AttributedString(String(decoding: bytes[start..<span.end], as: UTF8.self))
      if let color = color(span.kind) { piece.foregroundColor = color }
      if span.kind == .meta { piece.inlinePresentationIntent = .stronglyEmphasized }
      result.append(piece)
      start = span.end
    }
    return result
  }

  private static func color(_ kind: SyntaxHighlighter.Kind) -> Color? {
    switch kind {
    case .plain, .meta: nil
    case .keyword: keyword
    case .string: string
    case .comment: comment
    case .number, .property: constant
    case .type, .variable: type
    case .function: function
    case .tag, .added: tag
    case .removed: removed
    }
  }
}
