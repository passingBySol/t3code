import CryptoKit
import SwiftUI
import T3Core
import T3Net
import WebKit

/// A thread's browser tabs. The server keeps the tab records and announces
/// every change on `subscribePreviewEvents`; `preview.list` is the baseline.
/// Tabs without `runtime: "server"` are hosted here in a WKWebView, which
/// reports its navigation back with `preview.reportStatus`. Server tabs run in
/// the environment's own browser (where agents drive them through MCP); this
/// client watches them over `/api/preview-stream/ws` and can take control.
@MainActor @Observable
final class PreviewModel {
  var tabs: [JSON] = []
  var selected: String?
  var error: String?
  /// Bumped when another client or an agent opens a tab, to show the panel.
  var revealCount = 0
  /// A saved screenshot or recording, offered for Reveal / Copy path.
  var artifact: URL?

  @ObservationIgnored let connection: RpcConnection
  @ObservationIgnored let threadId: String
  @ObservationIgnored private var epoch: String?
  @ObservationIgnored private var revision = 0
  @ObservationIgnored private var listed = false
  /// Events that arrive before the list may be newer than it; replayed after.
  @ObservationIgnored private var early: [JSON] = []
  @ObservationIgnored private var browsers: [String: LocalBrowser] = [:]
  @ObservationIgnored private var capabilities: JSON = .null

  init(connection: RpcConnection, threadId: String, capabilities: JSON) {
    self.connection = connection
    self.threadId = threadId
    self.capabilities = capabilities
  }

  var current: JSON? { tabs.first { $0["tabId"]?.string == selected } }
  var environmentKey: String { connection.server.httpBase.absoluteString }

  func run() async {
    let events = connection.stream("subscribePreviewEvents", payload: [:])
    async let listed: Void = relist()
    async let configured: Void = loadCapabilities()
    do {
      for try await chunk in events { for event in chunk { apply(event) } }
    } catch {
      if !Task.isCancelled { self.error = "\(error)" }
    }
    _ = await (listed, configured)
  }

  private func loadCapabilities() async {
    // The environment's config usually arrived already; asking again costs a large frame per thread.
    if capabilities.isNull {
      capabilities = (try? await connection.call("server.getConfig", payload: [:]))?["environment"]?["capabilities"] ?? .null
    }
    if capabilities["serverBrowser"]?.bool == true { await BrowserProfiles.report(to: connection) }
  }

  private func relist() async {
    guard let result = try? await connection.call("preview.list", payload: Preview.list(threadId: threadId)) else { return }
    let resultEpoch = result["serverEpoch"]?.string
    let resultRevision = result["revision"]?.int ?? 0
    if listed, resultEpoch == epoch, resultRevision < revision { return }
    tabs = result["sessions"]?.array ?? []
    epoch = resultEpoch
    revision = resultRevision
    listed = true
    let pending = early
    early = []
    for event in pending where event["serverEpoch"]?.string == resultEpoch { apply(event, replay: true) }
    if current == nil { selected = tabs.last?["tabId"]?.string }
    browsers = browsers.filter { id, _ in tabs.contains { $0["tabId"]?.string == id } }
  }

  /// Mirrors the mobile client's `applyEvent` (apps/mobile/src/state/preview.ts).
  private func apply(_ event: JSON, replay: Bool = false) {
    guard event["threadId"]?.string == threadId, let tabId = event["tabId"]?.string else { return }
    guard listed else {
      early.append(event)
      return
    }
    // A restarted server resets revisions; only a fresh list is authoritative.
    if event["serverEpoch"]?.string != epoch {
      listed = false
      early = [event]
      Task { await relist() }
      return
    }
    let eventRevision = event["revision"]?.int ?? 0
    guard eventRevision > revision else { return }
    revision = eventRevision
    let index = tabs.firstIndex { $0["tabId"]?.string == tabId }
    switch event["type"]?.string {
    case "closed":
      if let index { tabs.remove(at: index) }
      browsers[tabId] = nil
      if selected == tabId { selected = tabs.last?["tabId"]?.string }
    case "failed":
      guard let index else { return }
      tabs[index] = tabs[index].setting("navStatus", [
        "_tag": "LoadFailed", "url": event["url"] ?? "", "title": event["title"] ?? "",
        "code": event["code"] ?? 0, "description": event["description"] ?? "",
      ])
    default:
      guard let snapshot = event["snapshot"] else { return }
      if let index { tabs[index] = snapshot } else { tabs.append(snapshot) }
      if event["type"]?.string == "opened", !replay, snapshot["reveal"]?.bool != false {
        selected = tabId
        revealCount += 1
      }
      guard let browser = browsers[tabId] else { return }
      browser.viewport = LocalBrowser.size(of: snapshot["viewport"])
      // `preview.navigate` from an agent or another client: this host loads it.
      if event["type"]?.string == "navigated", let url = snapshot["navStatus"]?["url"]?.string, !browser.isShowing(url) {
        Task { browser.load(await resolve(url)) }
      }
      if let request = event["request"] {
        if let clear = request["clear"]?.string { browser.clear(clear) }
        if request["hardReload"]?.bool == true { browser.webView.reloadFromOrigin() }
      }
    }
  }

  /// Server tabs reach the environment's own localhost, so only hosted tabs are forwarded.
  func open(_ input: String, profileId: String? = nil, runtime: String? = nil) async {
    var url = Preview.normalize(input)
    if let normalized = url, runtime == nil { url = await resolve(normalized) }
    do {
      let snapshot = try await connection.call(
        "preview.open", payload: Preview.open(threadId: threadId, url: url, profileId: profileId, runtime: runtime))
      selected = snapshot["tabId"]?.string
      error = nil
    } catch {
      self.error = "\(error)"
    }
  }

  /// Closed tabs for `view.reopenClosed` (closedViewStore.ts), incognito ones excepted.
  @ObservationIgnored private var closed: [(url: String, profileId: String?, runtime: String?)] = []

  func reopenClosed() -> Bool {
    guard let tab = closed.popLast() else { return false }
    Task { await open(tab.url, profileId: tab.profileId, runtime: tab.runtime) }
    return true
  }

  func close(_ tabId: String) async {
    if let tab = tabs.first(where: { $0["tabId"]?.string == tabId }), tab["profileId"]?.string != "incognito",
      let url = tab["navStatus"]?["url"]?.string
    {
      let profileId = tab["profileId"]?.string
      closed = closed.suffix(19) + [
        (url, profileId == "default" ? nil : profileId, tab["runtime"]?.string == "server" ? "server" : nil)
      ]
    }
    browsers[tabId]?.stopRecording()
    browsers[tabId] = nil
    await call("preview.close", Preview.close(threadId: threadId, tabId: tabId))
  }

  func call(_ method: String, _ payload: JSON) async {
    do {
      _ = try await connection.call(method, payload: payload)
      error = nil
    } catch {
      self.error = "\(error)"
    }
  }

  /// The page the tab's snapshot points at, loaded once when the tab first shows.
  func browser(for tab: JSON) -> LocalBrowser {
    let tabId = tab["tabId"]?.string ?? ""
    if let browser = browsers[tabId] { return browser }
    let profile = tab["profileId"]?.string ?? BrowserProfiles.defaultId
    let browser = LocalBrowser(dataStore: BrowserProfiles.dataStore(profile, environment: environmentKey)) {
      [weak self] status, back, forward in
      guard let self else { return }
      let payload = Preview.reportStatus(
        threadId: self.threadId, tabId: tabId, status: status, canGoBack: back, canGoForward: forward)
      Task { _ = try? await self.connection.call("preview.reportStatus", payload: payload) }
    }
    browser.resolve = { [weak self] url in await self?.resolve(url) ?? url }
    browser.viewport = LocalBrowser.size(of: tab["viewport"])
    if let url = tab["navStatus"]?["url"]?.string { Task { browser.load(await resolve(url)) } }
    browsers[tabId] = browser
    return browser
  }

  // MARK: Localhost forwarding

  /// A remote environment's loopback URL, rewritten to a local forward of it
  /// (`planForward`). Local environments and other URLs pass through.
  func resolve(_ url: String) async -> String {
    guard Debug.environment["T3_FORCE_PORT_FORWARD"] != nil || !Loopback.isLoopback(connection.server.httpBase.host() ?? ""),
      capabilities["loopbackTunnel"]?.bool != false, let port = Loopback.port(of: url)
    else { return url }
    let forwards = Self.forwards[environmentKey] ?? [:]
    // Already on one of this environment's local ports.
    if forwards.values.contains(where: { $0.localPort == port }) { return url }
    if let forward = forwards[port] { return Loopback.rewrite(url, localPort: forward.localPort) }
    // Concurrent resolves of one port share a start, so only one listener binds.
    let key = "\(environmentKey)|\(port)"
    let starting = Self.starting[key] ?? {
      let tunnel = tunnelURL(port: port)
      let task = Task { try await PortForwarder.start(remotePort: port, tunnelURL: tunnel) }
      Self.starting[key] = task
      return task
    }()
    do {
      let started = try await starting.value
      if Self.starting[key] == starting { Self.starting[key] = nil }
      // The first resolve to resume records it; the rest find it here.
      if let forward = Self.forwards[environmentKey]?[port] {
        if forward !== started { started.stop() }
        return Loopback.rewrite(url, localPort: forward.localPort)
      }
      Self.forwards[environmentKey, default: [:]][port] = started
      Debug.trace("forwarding \(environmentKey) localhost:\(port) on localhost:\(started.localPort)")
      return Loopback.rewrite(url, localPort: started.localPort)
    } catch {
      if Self.starting[key] == starting { Self.starting[key] = nil }
      self.error = "Could not forward localhost:\(port): \(error)"
      return url
    }
  }

  /// A forwarded URL as the environment sees it, so the address bar shows the
  /// remote's port rather than this Mac's forward of it.
  func display(_ url: String) -> String {
    guard let port = Loopback.port(of: url),
      let remote = Self.forwards[environmentKey]?.first(where: { $0.value.localPort == port })?.key
    else { return url }
    return Loopback.rewrite(url, localPort: remote)
  }

  /// Per environment, for the app's lifetime, like the desktop's forwards.
  private static var forwards: [String: [Int: PortForwarder]] = [:]
  /// In-flight `PortForwarder.start` by "<environment>|<port>".
  private static var starting: [String: Task<PortForwarder, Error>] = [:]

  private func tunnelURL(port: Int) -> @Sendable () async throws -> URL {
    let connection = connection
    let tickets = TicketCache(connection: connection)
    return {
      var components = URLComponents(url: connection.server.httpBase, resolvingAgainstBaseURL: false)!
      components.scheme = components.scheme == "https" ? "wss" : "ws"
      components.path = "/api/preview-tunnel"
      components.queryItems = [
        URLQueryItem(name: "port", value: String(port)), URLQueryItem(name: "wsTicket", value: try await tickets.ticket()),
      ]
      return components.url!
    }
  }
}

/// WebSocket tickets last five minutes; reuse one for four (portForwards.ts).
actor TicketCache {
  private let connection: RpcConnection
  private var cached: (ticket: String, at: Date)?
  init(connection: RpcConnection) { self.connection = connection }

  func ticket() async throws -> String {
    if let cached, cached.at.timeIntervalSinceNow > -240 { return cached.ticket }
    let ticket = try await connection.post("/api/auth/websocket-ticket", body: [:])["ticket"]?.string ?? ""
    cached = (ticket, Date())
    return ticket
  }
}


/// The user's browser profiles for views, which update when one is added or removed.
@MainActor @Observable final class BrowserProfileStore {
  static let shared = BrowserProfileStore()
  private(set) var user = BrowserProfiles.user

  func reload() { user = BrowserProfiles.user }
}

/// Browser profiles (`browserProfiles` / `browserDefaultProfileId` client
/// settings). Each persistent profile gets its own website data store per
/// environment, like the desktop's partitions; Incognito keeps nothing on disk.
enum BrowserProfiles {
  static let builtIn: [(id: String, name: String)] = [("default", "Default"), ("incognito", "Incognito")]

  static var user: [(id: String, name: String)] {
    get {
      (UserDefaults.standard.array(forKey: "browserProfiles") as? [[String: String]] ?? []).compactMap { record in
        guard let id = record["id"], let name = record["name"] else { return nil }
        return (id, name)
      }
    }
    set { UserDefaults.standard.set(newValue.map { ["id": $0.id, "name": $0.name] }, forKey: "browserProfiles") }
  }

  static var all: [(id: String, name: String)] { builtIn + user }

  static var defaultId: String {
    get { UserDefaults.standard.string(forKey: "browserDefaultProfileId") ?? "default" }
    set { UserDefaults.standard.set(newValue, forKey: "browserDefaultProfileId") }
  }

  @MainActor static func add(name: String) -> String {
    let id = "profile-" + UUID().uuidString.prefix(8).lowercased()
    user.append((id, String(name.prefix(48))))
    BrowserProfileStore.shared.reload()
    return id
  }

  @MainActor static func remove(_ id: String, environment: String) {
    user.removeAll { $0.id == id }
    BrowserProfileStore.shared.reload()
    if defaultId == id { defaultId = "default" }
    WKWebsiteDataStore.remove(forIdentifier: identifier(id, environment: environment)) { _ in }
  }

  /// `preview.reportProfiles`, so agents' `profileId` and `preview_status` know them.
  static func report(to connection: RpcConnection) async {
    _ = try? await connection.call("preview.reportProfiles", payload: Preview.reportProfiles(user, defaultProfileId: defaultId))
  }

  @MainActor private static var incognito: [String: WKWebsiteDataStore] = [:]

  @MainActor static func dataStore(_ profileId: String, environment: String) -> WKWebsiteDataStore {
    if profileId == "incognito" {
      if let store = incognito[environment] { return store }
      let store = WKWebsiteDataStore.nonPersistent()
      incognito[environment] = store
      return store
    }
    return WKWebsiteDataStore(forIdentifier: identifier(profileId, environment: environment))
  }

  /// Scope like `BrowserSession.ts`: the environment, plus the profile when not default.
  static func identifier(_ profileId: String, environment: String) -> UUID {
    let scope = profileId == "default" ? environment : "[\"\(environment)\",\"\(profileId)\"]"
    var bytes = Array(SHA256.hash(data: Data(scope.utf8)).prefix(16))
    bytes[6] = (bytes[6] & 0x0F) | 0x40
    bytes[8] = (bytes[8] & 0x3F) | 0x80
    return UUID(uuid: (
      bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
      bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
  }
}

/// A tab this client hosts. Reports status changes and every failure, like
/// the desktop's `buildReportInput`, plus late titles. Zoom and appearance stay
/// local, as on the desktop; the viewport comes from the tab's snapshot.
@MainActor @Observable
final class LocalBrowser: NSObject, WKNavigationDelegate, WKUIDelegate {
  var url = ""
  var loading = false
  var canGoBack = false
  var canGoForward = false
  var zoom: Double = 1 { didSet { webView.pageZoom = zoom } }
  var appearance = "system" {
    didSet { webView.appearance = appearance == "system" ? nil : NSAppearance(named: appearance == "dark" ? .darkAqua : .aqua) }
  }
  /// Fixed CSS size, or nil to fill the panel.
  var viewport: CGSize?
  var picking = false
  var recording: PageRecorder?

  @ObservationIgnored let webView: WKWebView
  @ObservationIgnored var resolve: ((String) async -> String)?
  @ObservationIgnored private let report: (PreviewNavStatus, Bool, Bool) -> Void
  @ObservationIgnored private var last: PreviewNavStatus?
  @ObservationIgnored private var observations: [NSKeyValueObservation] = []
  @ObservationIgnored var onPick: ((JSON) -> Void)?

  init(dataStore: WKWebsiteDataStore, report: @escaping (PreviewNavStatus, Bool, Bool) -> Void) {
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = dataStore
    webView = WKWebView(frame: .zero, configuration: configuration)
    self.report = report
    super.init()
    configuration.userContentController.add(PickHandler(browser: self), name: ElementPicker.handler)
    webView.navigationDelegate = self
    webView.uiDelegate = self
    webView.allowsBackForwardNavigationGestures = true
    webView.allowsMagnification = true
    // Client-side routing (pushState) changes the URL without a navigation,
    // and titles can land after `didFinish`.
    let settled: @Sendable () -> Void = { [weak self] in
      MainActor.assumeIsolated {
        guard let self, !self.webView.isLoading, let url = self.webView.url?.absoluteString else { return }
        self.send(.success(url: url, title: self.webView.title ?? ""))
      }
    }
    observations = [webView.observe(\.url) { _, _ in settled() }, webView.observe(\.title) { _, _ in settled() }]
  }

  static func size(of viewport: JSON?) -> CGSize? {
    guard let viewport, viewport["_tag"]?.string != "fill", let width = viewport["width"]?.number,
      let height = viewport["height"]?.number
    else { return nil }
    return CGSize(width: width, height: height)
  }

  func isShowing(_ text: String) -> Bool {
    [webView.url?.absoluteString, last?.url, url].contains { $0 == text }
  }

  func load(_ text: String) {
    guard let normalized = Preview.normalize(text), let target = URL(string: normalized) else { return }
    url = normalized
    webView.load(URLRequest(url: target))
  }

  /// The address bar: forwarded first when the environment is remote.
  func navigate(_ text: String) {
    guard let normalized = Preview.normalize(text) else { return }
    Task { load(await resolve?(normalized) ?? normalized) }
  }

  func clear(_ kind: String) {
    let types: Set<String> =
      kind == "cookies"
      ? [WKWebsiteDataTypeCookies, WKWebsiteDataTypeLocalStorage, WKWebsiteDataTypeSessionStorage, WKWebsiteDataTypeIndexedDBDatabases]
      : [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache]
    webView.configuration.websiteDataStore.removeData(ofTypes: types, modifiedSince: .distantPast) {}
  }

  func stopRecording() {
    guard let recorder = recording else { return }
    recording = nil
    Task { _ = await recorder.stop() }
  }

  private func send(_ status: PreviewNavStatus) {
    url = status.url
    loading = webView.isLoading
    canGoBack = webView.canGoBack
    canGoForward = webView.canGoForward
    if case .failed = status {} else if status == last { return }
    last = status
    report(status, canGoBack, canGoForward)
  }

  func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
    guard let url = webView.url?.absoluteString else { return }
    send(.loading(url: url, title: webView.title ?? ""))
  }

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    guard let url = webView.url?.absoluteString else { return }
    send(.success(url: url, title: webView.title ?? ""))
    // `T3_PREVIEW_PICK=<selector>` picks that element once, for scripted checks.
    if let selector = Debug.environment["T3_PREVIEW_PICK"], !scriptedPick {
      scriptedPick = true
      picking = true
      webView.evaluateJavaScript(ElementPicker.script + ";document.querySelector(\(JSON.string(selector).serialized())).click()")
    }
  }
  @ObservationIgnored private var scriptedPick = false

  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
    failed(error)
  }

  func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
    failed(error)
  }

  /// `target=_blank` links open in the same tab.
  func webView(
    _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
    for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures
  ) -> WKWebView? {
    if let url = navigationAction.request.url { webView.load(URLRequest(url: url)) }
    return nil
  }

  private func failed(_ error: Error) {
    let error = error as NSError
    // A newer navigation replaced this one.
    if error.domain == NSURLErrorDomain, error.code == NSURLErrorCancelled { return }
    let url = (error.userInfo[NSURLErrorFailingURLStringErrorKey] as? String) ?? webView.url?.absoluteString ?? url
    guard !url.isEmpty else { return }
    send(.failed(url: url, title: webView.title ?? "", code: error.code, description: error.localizedDescription))
  }
}

/// Holds the browser weakly: the content controller retains its handlers.
private final class PickHandler: NSObject, WKScriptMessageHandler {
  weak var browser: LocalBrowser?
  init(browser: LocalBrowser) { self.browser = browser }

  func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
    guard let data = try? JSONSerialization.data(withJSONObject: message.body), let value = try? JSON.parse(data) else { return }
    MainActor.assumeIsolated {
      browser?.picking = false
      if value["cancelled"]?.bool != true { browser?.onPick?(value) }
    }
  }
}

struct WebViewHost: NSViewRepresentable {
  let webView: WKWebView
  func makeNSView(context: Context) -> WKWebView { webView }
  func updateNSView(_ view: WKWebView, context: Context) {}
}

struct PreviewPanel: View {
  let model: PreviewModel
  @State private var address = ""
  @State private var naming = false
  @State private var profileName = ""
  @AppStorage("browserDefaultProfileId") private var defaultProfileId = "default"
  private let profiles = BrowserProfileStore.shared

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 4) {
        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 2) {
            ForEach(model.tabs.compactMap { $0["tabId"]?.string }, id: \.self) { tabId in
              let tab = model.tabs.first { $0["tabId"]?.string == tabId } ?? [:]
              HStack(spacing: 4) {
                Button { model.selected = tabId } label: {
                  HStack(spacing: 4) {
                    if tab["runtime"]?.string == "server" {
                      Image(systemName: "server.rack").font(.caption2).accessibilityLabel("Server browser")
                    }
                    if tab["profileId"]?.string == "incognito" {
                      Image(systemName: "eyeglasses").font(.caption2).accessibilityLabel("Incognito")
                    }
                    Text(Self.label(tab)).lineLimit(1).frame(maxWidth: 140)
                  }
                  .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(tabId == model.selected ? .isSelected : [])
                Button("Close tab", systemImage: "xmark") { Task { await model.close(tabId) } }
                  .labelStyle(.iconOnly).font(.caption2).help("Close tab")
              }
              .font(.caption)
              .padding(.horizontal, 8).padding(.vertical, 4)
              .background(tabId == model.selected ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 5))
            }
          }
        }
        Menu {
          ForEach(BrowserProfiles.builtIn + profiles.user, id: \.id) { profile in
            Button("New \(profile.name) tab") { Task { await model.open("", profileId: profile.id) } }
          }
          Divider()
          Picker("Default profile", selection: $defaultProfileId) {
            ForEach((BrowserProfiles.builtIn + profiles.user).filter { $0.id != "incognito" }, id: \.id) { Text($0.name).tag($0.id) }
          }
          Button("New profile…") { naming = true }
          Menu("Remove profile") {
            ForEach(profiles.user, id: \.id) { profile in
              Button(profile.name) {
                BrowserProfiles.remove(profile.id, environment: model.environmentKey)
                Task {
                  await BrowserProfiles.report(to: model.connection)
                  _ = try? await model.connection.call("preview.clearProfile", payload: Preview.clearProfile(profile.id))
                }
              }
            }
          }
          .disabled(profiles.user.isEmpty)
        } label: {
          Label("New tab", systemImage: "plus").labelStyle(.iconOnly)
        } primaryAction: {
          Task { await model.open("", profileId: BrowserProfiles.defaultId == "default" ? nil : BrowserProfiles.defaultId) }
        }
        .menuStyle(.borderlessButton).fixedSize().help("New tab")
      }
      .buttonStyle(.borderless)
      .padding(.horizontal, 8).padding(.vertical, 4)
      Divider()
      if let tab = model.current {
        if tab["runtime"]?.string == "server" {
          ServerTabView(model: model, tab: tab).id(tab["tabId"]?.string)
        } else {
          LocalTabView(model: model, tab: tab, browser: model.browser(for: tab)).id(tab["tabId"]?.string)
        }
      } else {
        HStack {
          TextField("Open a URL, e.g. localhost:5173", text: $address)
            .textFieldStyle(.roundedBorder)
            .onSubmit { Task { await model.open(address) } }
        }
        .padding(8)
        ContentUnavailableView(
          "No browser tabs", systemImage: "globe",
          description: Text("Open a page here, or ask the agent to open one."))
        // Fills the panel, so the tab bar and address field stay at the top.
        .frame(maxHeight: .infinity)
      }
      if let artifact = model.artifact {
        HStack(spacing: 8) {
          Text("Saved \(artifact.lastPathComponent)").lineLimit(1).truncationMode(.middle)
          Spacer()
          Button("Reveal") { NSWorkspace.shared.activateFileViewerSelecting([artifact]) }
          Button("Copy path") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(artifact.path, forType: .string)
          }
          Button("Dismiss", systemImage: "xmark") { model.artifact = nil }.labelStyle(.iconOnly)
        }
        .font(.caption).buttonStyle(.borderless).padding(8).background(.bar)
      }
      if let error = model.error {
        Button { model.error = nil } label: {
          Text(error).font(.caption).foregroundStyle(.red).lineLimit(3).padding(8)
        }
        .buttonStyle(.plain)
        .help("Dismiss")
        .accessibilityHint("Dismisses the error")
      }
    }
    .alert("New browser profile", isPresented: $naming) {
      TextField("Name", text: $profileName)
      Button("Create") {
        let name = profileName.trimmingCharacters(in: .whitespaces)
        profileName = ""
        guard !name.isEmpty else { return }
        let id = BrowserProfiles.add(name: name)
        Task {
          await BrowserProfiles.report(to: model.connection)
          await model.open("", profileId: id)
        }
      }
      Button("Cancel", role: .cancel) { profileName = "" }
    }
  }

  static func label(_ tab: JSON) -> String {
    let title = tab["navStatus"]?["title"]?.string ?? ""
    if !title.isEmpty { return title }
    guard let url = tab["navStatus"]?["url"]?.string else { return "New tab" }
    return URL(string: url)?.host() ?? url
  }
}

/// Zoom, appearance and viewport controls shared by both tab kinds.
struct PreviewViewMenu: View {
  let zoom: Double
  let appearance: String
  let viewport: JSON?
  let setZoom: (Double) -> Void
  let setAppearance: (String) -> Void
  let setViewport: (JSON) -> Void
  let hardReload: () -> Void
  let clear: (String) -> Void

  var body: some View {
    Menu {
      Section("Zoom \(Int((zoom * 100).rounded()))%") {
        Button("Zoom In") { step(1) }.disabled(zoom >= Preview.zoomLevels.last!)
        Button("Zoom Out") { step(-1) }.disabled(zoom <= Preview.zoomLevels.first!)
        Button("Actual Size") { setZoom(1) }.disabled(zoom == 1)
      }
      Picker("Appearance", selection: Binding(get: { appearance }, set: { setAppearance($0) })) {
        Text("System").tag("system")
        Text("Light").tag("light")
        Text("Dark").tag("dark")
      }
      Picker("Viewport", selection: Binding(get: { viewport?["presetId"]?.string ?? "fill" }, set: { pick($0) })) {
        Text("Fill panel").tag("fill")
        ForEach(Preview.viewportPresets, id: \.id) { preset in
          Text("\(preset.label) · \(preset.width) × \(preset.height)").tag(preset.id)
        }
      }
      Divider()
      Button("Hard Reload", action: hardReload)
      Button("Clear Cookies") { clear("cookies") }
      Button("Clear Cache") { clear("cache") }
    } label: {
      Label("View options", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
    }
    .menuStyle(.borderlessButton).fixedSize().help("View options")
  }

  private func step(_ direction: Int) { setZoom(Self.zoom(zoom, step: direction)) }

  static func zoom(_ zoom: Double, step direction: Int) -> Double {
    let index = Preview.zoomLevels.firstIndex { $0 >= zoom - 0.001 } ?? 7
    return Preview.zoomLevels[max(0, min(Preview.zoomLevels.count - 1, index + direction))]
  }

  /// `preview.*` commands while the page has focus (`when: previewFocus`).
  static func handlers(zoom: Double, setZoom: @escaping (Double) -> Void, reload: @escaping () -> Void, focusURL: @escaping () -> Void)
    -> [String: () -> Bool]
  {
    func run(_ action: @escaping () -> Void) -> () -> Bool {
      {
        action()
        return true
      }
    }
    return [
      "preview.refresh": run(reload),
      "preview.focusUrl": run(focusURL),
      "preview.zoomIn": run { setZoom(Self.zoom(zoom, step: 1)) },
      "preview.zoomOut": run { setZoom(Self.zoom(zoom, step: -1)) },
      "preview.resetZoom": run { setZoom(1) },
    ]
  }

  private func pick(_ id: String) {
    let preset = Preview.viewportPresets.first { $0.id == id }
    setViewport(Preview.viewport(presetId: preset?.id, width: preset?.width ?? 0, height: preset?.height ?? 0))
  }
}

private struct LocalTabView: View {
  let model: PreviewModel
  let tab: JSON
  let browser: LocalBrowser
  @State private var address = ""
  @FocusState private var addressFocused: Bool

  private var tabId: String { tab["tabId"]?.string ?? "" }

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 6) {
        Button { browser.webView.goBack() } label: { Image(systemName: "chevron.left") }.disabled(!browser.canGoBack)
          .accessibilityLabel("Back")
        Button { browser.webView.goForward() } label: { Image(systemName: "chevron.right") }.disabled(!browser.canGoForward)
          .accessibilityLabel("Forward")
        Button { if browser.loading { browser.webView.stopLoading() } else { browser.webView.reload() } } label: {
          Image(systemName: browser.loading ? "xmark" : "arrow.clockwise")
        }
        .accessibilityLabel(browser.loading ? "Stop loading" : "Reload")
        TextField("URL", text: $address)
          .textFieldStyle(.roundedBorder)
          .focused($addressFocused)
          .onSubmit { browser.navigate(address) }
        Button { pick() } label: { Image(systemName: "cursorarrow.rays") }
          .help(browser.picking ? "Picking: click an element, Esc cancels" : "Pick an element for the composer")
          .accessibilityLabel("Pick an element")
          .foregroundStyle(browser.picking ? Theme.primary : .primary)
        Button { capture() } label: { Image(systemName: "camera") }.help("Screenshot").accessibilityLabel("Screenshot")
        Button { record() } label: {
          Image(systemName: browser.recording == nil ? "record.circle" : "stop.circle.fill")
            .foregroundStyle(browser.recording == nil ? Color.primary : Color.red)
        }
        .help(browser.recording == nil ? "Record" : "Stop recording")
        .accessibilityLabel(browser.recording == nil ? "Record" : "Stop recording")
        PreviewViewMenu(
          zoom: browser.zoom, appearance: browser.appearance, viewport: tab["viewport"],
          setZoom: { browser.zoom = $0 }, setAppearance: { browser.appearance = $0 },
          setViewport: { viewport in
            browser.viewport = LocalBrowser.size(of: viewport)
            Task { await model.call("preview.resize", Preview.resize(threadId: model.threadId, tabId: tabId, viewport: viewport)) }
          },
          hardReload: { browser.webView.reloadFromOrigin() }, clear: { browser.clear($0) })
      }
      .buttonStyle(.borderless)
      .padding(6)
      if let viewport = browser.viewport {
        ScrollView([.horizontal, .vertical]) {
          WebViewHost(webView: browser.webView).frame(width: viewport.width, height: viewport.height)
        }
        .background(Theme.muted)
      } else {
        WebViewHost(webView: browser.webView)
      }
    }
    .onAppear {
      address = model.display(browser.url)
      browser.onPick = { [weak model, weak browser] element in
        guard let model, let browser else { return }
        Task { await ElementPicker.deliver(element, from: browser, model: model) }
      }
    }
    .onChange(of: browser.url) { address = model.display(browser.url) }
    .shortcutHandlers(
      PreviewViewMenu.handlers(
        zoom: browser.zoom, setZoom: { browser.zoom = $0 }, reload: { browser.webView.reload() },
        focusURL: { addressFocused = true }))
  }

  private func pick() {
    if browser.picking {
      browser.webView.evaluateJavaScript(ElementPicker.cancelScript)
      browser.picking = false
    } else {
      browser.picking = true
      browser.webView.evaluateJavaScript(ElementPicker.script)
    }
  }

  private func capture() {
    browser.webView.takeSnapshot(with: nil) { image, _ in
      MainActor.assumeIsolated {
        guard let image, let png = image.png else { return }
        model.artifact = try? Artifacts.save(png, kind: "screenshot", ext: "png")
      }
    }
  }

  private func record() {
    if let recorder = browser.recording {
      browser.recording = nil
      Task { model.artifact = await recorder.stop() }
    } else {
      do { browser.recording = try PageRecorder(webView: browser.webView) } catch { model.error = "\(error)" }
    }
  }
}

/// Hosts a thread's browser panel beside the chat and keeps its tab
/// subscription alive while the thread is open, so agent-opened tabs show it.
struct PreviewHost: ViewModifier {
  let threadId: String
  @Binding var shown: Bool
  @Environment(\.rpcConnection) private var connection
  @Environment(\.serverCapabilities) private var capabilities
  @State private var model: PreviewModel?
  @State private var anchor = WindowAnchor()

  func body(content: Content) -> some View {
    // Not `.inspector`: even hidden, it widens the window's minimum and clips the sidebar.
    // A fixed width: the page frames' and tab strip's ideal widths would otherwise push the chat and sidebar out of the window.
    HStack(spacing: 0) {
      content.background(anchor)
      if shown {
        Divider()
        Group {
          if let model { PreviewPanel(model: model) } else { Text("Not connected").foregroundStyle(.secondary) }
        }
        .frame(width: 360)
        .clipped()
        .shortcutAnchor("preview")
      }
    }
    .shortcutHandlers(handlers)
    .task(id: connection.map(ObjectIdentifier.init)) {
      guard let connection else { return }
      let model = PreviewModel(connection: connection, threadId: threadId, capabilities: capabilities)
      self.model = model
      // `T3_PREVIEW_OPEN=<url>` or `server:<url>` opens a tab at launch, for scripted checks.
      if let url = Debug.environment["T3_PREVIEW_OPEN"] {
        shown = true
        let server = url.hasPrefix("server:")
        Task { await model.open(server ? String(url.dropFirst(7)) : url, runtime: server ? "server" : nil) }
      }
      await model.run()
    }
    .onChange(of: model?.revealCount) { _, count in
      if (count ?? 0) > 0 { shown = true }
    }
    // Terminal links (⌘-click) open here.
    .onReceive(NotificationCenter.default.publisher(for: .openInPreview)) { note in
      guard note.userInfo?["threadId"] as? String == threadId, let url = note.userInfo?["url"] as? String, let model else { return }
      shown = true
      Task { await model.open(url) }
    }
    // The chat keeps its minimum width, so a narrow window grows to fit the panel instead of clipping the sidebar.
    .onChange(of: shown) { _, shown in
      guard shown, let window = anchor.window, let screen = window.screen?.visibleFrame, window.frame.width < 1260
      else { return }
      var frame = window.frame
      frame.size.width = min(1260, screen.width)
      frame.origin.x = max(screen.minX, min(frame.minX, screen.maxX - frame.width))
      window.setFrame(frame, display: true)
    }
  }
}

extension PreviewHost {
  /// The browser panel is this client's right panel: its tabs are the surfaces.
  private var handlers: [String: () -> Bool] {
    let toggle = {
      shown.toggle()
      return true
    }
    return [
      "preview.toggle": toggle,
      "rightPanel.toggle": toggle,
      "rightPanel.new": {
        guard shown, let model else { return false }
        Task { await model.open("", profileId: BrowserProfiles.defaultId == "default" ? nil : BrowserProfiles.defaultId) }
        return true
      },
      // Closes the active tab; with none left, the panel.
      "rightPanel.close": {
        guard shown else { return false }
        if let model, let tabId = model.selected, model.current != nil {
          Task { await model.close(tabId) }
        } else {
          shown = false
        }
        return true
      },
      "view.reopenClosed": {
        guard let model, model.reopenClosed() else { return false }
        shown = true
        return true
      },
    ]
  }
}

/// Finds the hosting window; the panel can open while the app is in the background, with no key window.
struct WindowAnchor: NSViewRepresentable {
  final class Box { weak var view: NSView? }
  let box = Box()
  var window: NSWindow? { box.view?.window }
  func makeNSView(context: Context) -> NSView {
    let view = NSView()
    box.view = view
    return view
  }
  func updateNSView(_ view: NSView, context: Context) {}
}
