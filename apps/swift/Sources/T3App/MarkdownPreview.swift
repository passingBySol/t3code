import AppKit
import SwiftUI

/// `T3_MARKDOWN_PREVIEW=<file>` opens a window rendering that markdown file
/// the way a transcript row does: measured with `sizeThatFits` at the lane
/// width and framed at that height, so a wrong measurement clips or leaves a
/// gap. `T3_MARKDOWN_STREAM=1` grows the text like a streaming reply.
@MainActor enum MarkdownPreview {
  private static var window: NSWindow?

  static func openIfRequested() {
    guard let path = Debug.environment["T3_MARKDOWN_PREVIEW"],
      let text = try? String(contentsOfFile: path, encoding: .utf8)
    else { return }
    let width: CGFloat = 720
    let document = FlippedView()
    let host = NSHostingController(rootView: PreviewRow(text: ""))
    document.addSubview(host.view)
    let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: width + 64, height: 900))
    scroll.hasVerticalScroller = true
    scroll.drawsBackground = false
    scroll.documentView = document
    let window = NSWindow(
      contentRect: scroll.frame, styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    window.title = "Markdown preview"
    window.contentView = scroll
    window.backgroundColor = NSColor(Theme.background)
    window.makeKeyAndOrderFront(nil)
    Self.window = window

    func show(_ text: String) {
      host.rootView = PreviewRow(text: text)
      let height = max(1, host.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height.rounded(.up))
      host.view.frame = NSRect(x: 24, y: 24, width: width, height: height)
      document.frame = NSRect(x: 0, y: 0, width: width + 48, height: height + 48)
      Debug.trace("markdown preview: \(text.utf8.count) bytes measured \(height)pt")
    }

    guard Debug.environment["T3_MARKDOWN_STREAM"] != nil else { return show(text) }
    Task {
      var end = text.startIndex
      while end < text.endIndex {
        end = text.index(end, offsetBy: 24, limitedBy: text.endIndex) ?? text.endIndex
        let start = CACurrentMediaTime()
        show(String(text[..<end]))
        Debug.trace(String(format: "markdown preview: update %.2fms", (CACurrentMediaTime() - start) * 1000))
        try? await Task.sleep(for: .milliseconds(30))
      }
    }
  }

  private struct PreviewRow: View {
    let text: String
    var body: some View { MarkdownView(text: text).environment(\.transcriptSelectable, true) }
  }

  private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
  }
}
