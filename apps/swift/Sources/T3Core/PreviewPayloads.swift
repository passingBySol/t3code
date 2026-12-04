import Foundation

/// Preview (browser panel) RPC inputs (packages/contracts/src/preview.ts).
/// `t3-parity preview-payloads` prints one of each so
/// `harness/check-commands.ts` can decode them.
public enum PreviewNavStatus: Equatable, Sendable {
  case loading(url: String, title: String)
  case success(url: String, title: String)
  case failed(url: String, title: String, code: Int, description: String)

  var json: JSON {
    switch self {
    case .loading(let url, let title): ["_tag": "Loading", "url": .string(Preview.clip(url, 2048)), "title": .string(Preview.clip(title, 512))]
    case .success(let url, let title): ["_tag": "Success", "url": .string(Preview.clip(url, 2048)), "title": .string(Preview.clip(title, 512))]
    case .failed(let url, let title, let code, let description):
      [
        "_tag": "LoadFailed", "url": .string(Preview.clip(url, 2048)), "title": .string(Preview.clip(title, 512)),
        "code": .number(Double(code)), "description": .string(description),
      ]
    }
  }

  public var url: String {
    switch self {
    case .loading(let url, _), .success(let url, _), .failed(let url, _, _, _): url
    }
  }
}

public enum Preview {
  static func clip(_ text: String, _ limit: Int) -> String {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.count <= limit ? trimmed : String(trimmed.prefix(limit))
  }

  /// Address bar input → URL, like the agent tools: loopback hosts use http,
  /// other schemeless hosts https.
  public static func normalize(_ input: String) -> String? {
    let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return nil }
    if text.range(of: "^[a-zA-Z][a-zA-Z0-9+.-]*://", options: .regularExpression) != nil { return text }
    let host = text.split(separator: "/").first.map(String.init)?.split(separator: ":").first.map(String.init) ?? ""
    let loopback = host == "localhost" || host.hasSuffix(".localhost") || host.hasPrefix("127.") || host == "0.0.0.0" || text.hasPrefix("[::1]")
    return (loopback ? "http://" : "https://") + text
  }

  /// `preview.open`. Without `runtime` this client hosts the tab (the desktop
  /// runtime); `"server"` runs it in the environment's browser.
  public static func open(threadId: String, url: String?, profileId: String? = nil, runtime: String? = nil) -> JSON {
    var input: [String: JSON] = ["threadId": .string(threadId)]
    if let url, !url.isEmpty { input["url"] = .string(clip(url, 2048)) }
    if let profileId { input["profileId"] = .string(profileId) }
    if let runtime { input["runtime"] = .string(runtime) }
    return .object(input)
  }

  /// `PREVIEW_ZOOM_LEVELS`.
  public static let zoomLevels: [Double] = [
    0.25, 0.33, 0.5, 0.67, 0.75, 0.8, 0.9, 1, 1.1, 1.25, 1.5, 1.75, 2, 2.5, 3, 4, 5,
  ]

  /// `PREVIEW_VIEWPORT_PRESETS` (packages/shared/src/previewViewport.ts), in Chrome DevTools order.
  public static let viewportPresets: [(id: String, label: String, width: Int, height: Int)] = [
    ("iphone-se", "iPhone SE", 375, 667), ("iphone-xr", "iPhone XR", 414, 896),
    ("iphone-12-pro", "iPhone 12 Pro", 390, 844), ("iphone-14-pro-max", "iPhone 14 Pro Max", 430, 932),
    ("pixel-7", "Pixel 7", 412, 915), ("samsung-galaxy-s8-plus", "Samsung Galaxy S8+", 360, 740),
    ("samsung-galaxy-s20-ultra", "Samsung Galaxy S20 Ultra", 412, 915), ("ipad-mini", "iPad Mini", 768, 1024),
    ("ipad-air", "iPad Air", 820, 1180), ("ipad-pro", "iPad Pro", 1024, 1366),
    ("surface-pro-7", "Surface Pro 7", 912, 1368), ("surface-duo", "Surface Duo", 540, 720),
    ("galaxy-z-fold-5", "Galaxy Z Fold 5", 344, 882), ("asus-zenbook-fold", "Asus Zenbook Fold", 853, 1280),
    ("samsung-galaxy-a51-71", "Samsung Galaxy A51/71", 412, 914), ("nest-hub", "Nest Hub", 1024, 600),
    ("nest-hub-max", "Nest Hub Max", 1280, 800),
  ]

  /// A `PreviewViewportSetting`: nil fills the panel.
  public static func viewport(presetId: String?, width: Int = 0, height: Int = 0) -> JSON {
    guard let presetId else { return ["_tag": "fill"] }
    return ["_tag": "preset", "presetId": .string(presetId), "width": .number(Double(width)), "height": .number(Double(height))]
  }

  public static func resize(threadId: String, tabId: String, viewport: JSON) -> JSON {
    ["threadId": .string(threadId), "tabId": .string(tabId), "viewport": viewport]
  }

  /// `preview.adjust`: `colorScheme` system / light / dark, a zoom ladder step,
  /// a hard reload, or clearing `cookies` / `cache`.
  public static func adjust(
    threadId: String, tabId: String, colorScheme: String? = nil, zoomFactor: Double? = nil,
    hardReload: Bool = false, clear: String? = nil
  ) -> JSON {
    var input: [String: JSON] = ["threadId": .string(threadId), "tabId": .string(tabId)]
    if let colorScheme { input["colorScheme"] = .string(colorScheme) }
    if let zoomFactor { input["zoomFactor"] = .number(zoomFactor) }
    if hardReload { input["hardReload"] = true }
    if let clear { input["clear"] = .string(clear) }
    return .object(input)
  }

  /// `preview.reportProfiles`: the user's own profiles (built-ins are implied).
  public static func reportProfiles(_ profiles: [(id: String, name: String)], defaultProfileId: String) -> JSON {
    [
      "profiles": .array(profiles.prefix(24).map { ["id": .string($0.id), "name": .string(clip($0.name, 48)), "kind": "persistent"] }),
      "defaultProfileId": .string(defaultProfileId),
    ]
  }

  public static func clearProfile(_ profileId: String) -> JSON { ["profileId": .string(profileId)] }

  public static func close(threadId: String, tabId: String) -> JSON {
    ["threadId": .string(threadId), "tabId": .string(tabId)]
  }

  public static func list(threadId: String) -> JSON { ["threadId": .string(threadId)] }

  public static func reportStatus(
    threadId: String, tabId: String, status: PreviewNavStatus, canGoBack: Bool, canGoForward: Bool
  ) -> JSON {
    [
      "threadId": .string(threadId), "tabId": .string(tabId), "navStatus": status.json,
      "canGoBack": .bool(canGoBack), "canGoForward": .bool(canGoForward),
    ]
  }

  public static let catalog: [(method: String, payload: JSON)] = [
    ("preview.open", open(threadId: "thread-1", url: "http://localhost:5173")),
    ("preview.open", open(threadId: "thread-1", url: nil)),
    ("preview.open", open(threadId: "thread-1", url: nil, profileId: "incognito")),
    ("preview.resize", resize(threadId: "thread-1", tabId: "tab-1", viewport: viewport(presetId: nil))),
    ("preview.resize", resize(threadId: "thread-1", tabId: "tab-1", viewport: viewport(presetId: "iphone-se", width: 375, height: 667))),
    ("preview.adjust", adjust(threadId: "thread-1", tabId: "tab-1", colorScheme: "dark", zoomFactor: 1.25)),
    ("preview.adjust", adjust(threadId: "thread-1", tabId: "tab-1", hardReload: true, clear: "cookies")),
    ("preview.reportProfiles", reportProfiles([("work", "Work")], defaultProfileId: "default")),
    ("preview.clearProfile", clearProfile("work")),
    ("preview.close", close(threadId: "thread-1", tabId: "tab-1")),
    ("preview.list", list(threadId: "thread-1")),
    ("preview.reportStatus", reportStatus(
      threadId: "thread-1", tabId: "tab-1", status: .loading(url: "http://localhost:5173/", title: ""),
      canGoBack: false, canGoForward: false)),
    ("preview.reportStatus", reportStatus(
      threadId: "thread-1", tabId: "tab-1", status: .success(url: "http://localhost:5173/a", title: String(repeating: "t", count: 600)),
      canGoBack: true, canGoForward: false)),
    ("preview.reportStatus", reportStatus(
      threadId: "thread-1", tabId: "tab-1",
      status: .failed(url: "http://localhost:1/", title: "", code: -1004, description: "Could not connect to the server."),
      canGoBack: false, canGoForward: true)),
  ]
}
