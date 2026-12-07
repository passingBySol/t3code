import AppKit
import SwiftUI
import T3Core
import T3Net
import WebKit

/// packages/shared/src/htmlRender.ts `HtmlRenderReference`: a page an agent
/// published with `html_render`, stored by the server as an HTML attachment.
struct HtmlPage: Equatable {
  let attachmentId: String
  let title: String
  let height: Double
  /// (width, height) pairs the server measured, by ascending width.
  let heights: [[Double]]

  static let minHeight = 80.0
  static let maxHeight = 2_000.0
  static let maxFitHeight = 20_000.0
  static let columnWidth = 728.0

  /// `htmlRenderFromToolItem`: only T3's own tool counts, and only when it succeeded.
  init?(item: JSON) {
    guard let name = item["toolName"]?.string,
      name == "html_render" || name.hasSuffix("__html_render") || name.hasSuffix(".html_render"),
      let output = item["output"], output["isError"]?.bool != true
    else { return nil }
    // Snapshots carry the compacted output (`compactDynamicToolOutput`); raw results nest it.
    let reference =
      output["htmlRender"] ?? output["structuredContent"]?["htmlRender"]
      ?? output["content"]?.string.flatMap { try? JSON.parse($0) }?["htmlRender"]
    guard let reference, let id = reference["attachmentId"]?.string, !id.isEmpty,
      let title = reference["title"]?.string, let height = reference["height"]?.number
    else { return nil }
    attachmentId = id
    self.title = title
    self.height = height
    heights = (reference["heights"]?.array ?? []).compactMap { pair in
      guard let values = pair.array?.compactMap(\.number), values.count == 2 else { return nil }
      return [values[0], Self.clamp(values[1])]
    }.sorted { $0[0] < $1[0] }
  }

  static func clamp(_ height: Double) -> Double { min(maxHeight, max(minHeight, height.rounded())) }

  /// `htmlRenderFrameHeight`: the live page's height once it reports one,
  /// before that the server's measurement nearest this width.
  func frameHeight(width: Double, content: Double?) -> Double {
    if let content { return min(Self.maxFitHeight, max(Self.minHeight, content.rounded(.up))) }
    guard !heights.isEmpty else { return Self.clamp(height) }
    let cap = measured(at: Self.columnWidth) > height ? height : Self.maxHeight
    return Self.clamp(min(cap, measured(at: width)))
  }

  private func measured(at width: Double) -> Double {
    let high = heights.firstIndex { $0[0] >= width } ?? heights.count - 1
    let low = heights[high][0] == width ? high : max(0, high - 1)
    return max(heights[low][1], heights[high][1])
  }

  var fileName: String {
    let cleaned = title.unicodeScalars.map { "\\/:*?\"<>|".unicodeScalars.contains($0) || $0.properties.generalCategory == .control ? " " : String($0) }
      .joined().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    let name = String(cleaned.prefix(120)).trimmingCharacters(in: .whitespaces)
    return "\(name.isEmpty ? "Page" : name).html"
  }
}

/// HtmlRenderFrame.tsx: the page inline in the transcript, fitted to its height.
struct HtmlPageView: View {
  let page: HtmlPage
  @Environment(\.rpcConnection) private var connection
  @Environment(\.colorScheme) private var colorScheme
  @State private var url: URL?
  @State private var failed = false
  @State private var contentHeight: Double?
  @State private var width = HtmlPage.columnWidth

  var body: some View {
    let theme = HtmlPageTheme(dark: colorScheme == .dark, palette: ThemeStore.shared.palette(ThemeStore.shared.selectedId) ?? .standard)
    ZStack {
      if let url {
        HtmlPageWebView(url: url, theme: theme, contentHeight: $contentHeight)
      } else if failed {
        Text("Unable to load \(page.title)").font(Theme.Text.xs).foregroundStyle(Theme.mutedForeground)
      }
    }
    .frame(maxWidth: .infinity)
    .frame(height: page.frameHeight(width: width, content: contentHeight))
    .onGeometryChange(for: Double.self) { $0.size.width } action: { width = $0 }
    .task(id: page.attachmentId) { await load() }
  }

  private func load() async {
    guard url == nil, let connection else { return }
    let payload: JSON = [
      "resource": [
        "_tag": "attachment", "attachmentId": .string(page.attachmentId), "fileName": .string(page.fileName),
        "mimeType": "text/html", "disposition": "inline",
      ]
    ]
    guard let result = try? await connection.call("assets.createUrl", payload: payload),
      let relative = result["relativeUrl"]?.string, let resolved = connection.resolve(relative)
    else {
      failed = true
      return
    }
    url = resolved
  }
}

/// `htmlRenderTheme`: the reader's theme as the CSS variables a page styles with.
struct HtmlPageTheme: Equatable {
  let dark: Bool
  let variables: [String: String]

  init(dark: Bool, palette: ThemePalette) {
    self.dark = dark
    let colors = (dark ? palette.dark : palette.light).map { String(format: "#%06x", $0 & 0xFF_FFFF) }
    let color = { (role: Int) in colors.indices.contains(role) ? colors[role] : "#808080" }
    let (canvas, text, surface, muted, mutedText, accentSurface) = (color(0), color(1), color(2), color(4), color(5), color(6))
    let (border, input, action, error, warning) = (color(7), color(8), color(9), color(10), color(11))
    let chart = dark ? ["#2dd4bf", "#fbbf24", "#c084fc", "#fb7185", "#a3e635"] : ["#0d9488", "#d97706", "#9333ea", "#e11d48", "#65a30d"]
    var variables = [
      "--background": canvas, "--foreground": text, "--muted": muted, "--muted-foreground": mutedText,
      "--card": surface, "--card-foreground": text, "--popover": surface, "--popover-foreground": text,
      "--secondary": muted, "--secondary-foreground": text, "--border": border, "--input": input, "--ring": action,
      "--primary": action, "--primary-foreground": "#ffffff", "--accent": action, "--accent-foreground": "#ffffff",
      "--accent-surface": accentSurface, "--accent-surface-foreground": text,
      "--destructive": error, "--destructive-foreground": error,
      "--destructive-surface": "color-mix(in srgb, \(error) 12%, transparent)",
      "--warning": warning, "--warning-foreground": warning,
      "--warning-surface": "color-mix(in srgb, \(warning) 12%, transparent)",
      "--success": "#10b981", "--success-foreground": dark ? "#34d399" : "#047857",
      "--info": "#3b82f6", "--info-foreground": dark ? "#60a5fa" : "#1d4ed8",
      "--code-background": muted, "--code-foreground": text, "--chart-1": action, "--radius": "0.625rem",
      "--font-sans": "-apple-system, BlinkMacSystemFont, \"Segoe UI\", system-ui, sans-serif",
      "--font-mono": "\"SF Mono\", \"SFMono-Regular\", Menlo, Consolas, \"Liberation Mono\", monospace",
    ]
    for (index, value) in chart.enumerated() { variables["--chart-\(index + 2)"] = value }
    self.variables = variables
  }

  var json: String {
    let theme: JSON = ["appearance": .string(dark ? "dark" : "light"), "variables": .object(variables.mapValues { .string($0) })]
    return theme.serialized()
  }

  /// `htmlRenderThemeFragment`, read by the bootstrap the server put in the page.
  var fragment: String {
    let unreserved = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.!~*'()")
    return "#t3-theme=" + (json.addingPercentEncoding(withAllowedCharacters: unreserved) ?? "")
  }
}

/// Wheel and trackpad scrolling go to the transcript: the frame fits the page,
/// so the page itself never needs to scroll.
final class PageWebView: WKWebView {
  override func scrollWheel(with event: NSEvent) { nextResponder?.scrollWheel(with: event) }
}

private struct HtmlPageWebView: NSViewRepresentable {
  let url: URL
  let theme: HtmlPageTheme
  @Binding var contentHeight: Double?

  // The bootstrap only reports its height to a parent frame; a top-level page reports it here.
  private static let sizeScript =
    "(function(){var h;function z(){var r=document.documentElement,v=Math.ceil(r.scrollHeight>r.clientHeight?r.scrollHeight:r.getBoundingClientRect().height);if(v===h)return;h=v;webkit.messageHandlers.t3Size.postMessage(v);}var o=new ResizeObserver(z);o.observe(document.documentElement);if(document.body)o.observe(document.body);addEventListener('load',z);z();})()"

  func makeCoordinator() -> Coordinator { Coordinator(contentHeight: $contentHeight) }

  func makeNSView(context: Context) -> PageWebView {
    let configuration = WKWebViewConfiguration()
    configuration.userContentController.add(context.coordinator, name: "t3Size")
    configuration.userContentController.addUserScript(
      WKUserScript(source: Self.sizeScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
    let view = PageWebView(frame: .zero, configuration: configuration)
    view.setValue(false, forKey: "drawsBackground")
    view.navigationDelegate = context.coordinator
    view.uiDelegate = context.coordinator
    context.coordinator.theme = theme
    view.load(URLRequest(url: URL(string: url.absoluteString + theme.fragment) ?? url))
    return view
  }

  func updateNSView(_ view: PageWebView, context: Context) {
    guard context.coordinator.theme != theme else { return }
    context.coordinator.theme = theme
    view.evaluateJavaScript(
      "window.postMessage({jsonrpc:'2.0',method:'ui/notifications/host-context-changed',params:{theme:'\(theme.dark ? "dark" : "light")',styles:{variables:(\(theme.json)).variables}}},'*')")
  }

  static func dismantleNSView(_ view: PageWebView, coordinator: Coordinator) {
    view.configuration.userContentController.removeScriptMessageHandler(forName: "t3Size")
  }

  final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
    var contentHeight: Binding<Double?>
    var theme: HtmlPageTheme?

    init(contentHeight: Binding<Double?>) { self.contentHeight = contentHeight }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
      guard let height = message.body as? Double, height > 0 else { return }
      contentHeight.wrappedValue = height
    }

    /// Links never replace the page inside the thread; they open in the browser.
    func webView(
      _ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
      decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
      guard action.navigationType == .linkActivated, let url = action.request.url else { return decisionHandler(.allow) }
      decisionHandler(.cancel)
      if url.scheme == "http" || url.scheme == "https" { NSWorkspace.shared.open(url) }
    }

    /// The bootstrap gives a top-level page's links `target=_blank`.
    func webView(
      _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
      for action: WKNavigationAction, windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
      if let url = action.request.url, url.scheme == "http" || url.scheme == "https" { NSWorkspace.shared.open(url) }
      return nil
    }
  }
}
