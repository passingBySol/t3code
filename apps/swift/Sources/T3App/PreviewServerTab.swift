import SwiftUI
import T3Core
import T3Net

/// A server-hosted tab over `/api/preview-stream/ws`
/// (packages/client-runtime/src/preview/serverBrowserStream.ts): JPEG frames
/// with one `ack` each, control negotiated in-band, input in page CSS px.
/// Attaching with operate access takes control when nobody holds the tab.
@MainActor @Observable
final class ServerTabStream {
  var frame: CGImage?
  var status: String? = "Connecting…"
  /// `agent`, `you`, `another-viewer` or `unclaimed`.
  var controller: String?
  var canOperate = false
  /// The page's CSS viewport, the coordinate space for input.
  var page: CGSize?
  var dialog: JSON?
  var popup: String?

  @ObservationIgnored private var socket: URLSessionWebSocketTask?

  var controlling: Bool { controller == "you" }

  func run(connection: RpcConnection, threadId: String, tabId: String) async {
    var failures = 0
    while !Task.isCancelled {
      var closeCode = 0
      do {
        // URLSession's upgrade can't be retried with a fresh DPoP proof, so use a ticket like the web.
        let ticket = try await connection.post("/api/auth/websocket-ticket", body: [:])["ticket"]?.string ?? ""
        var components = URLComponents(url: connection.server.httpBase, resolvingAgainstBaseURL: false)!
        components.scheme = components.scheme == "https" ? "wss" : "ws"
        components.path = "/api/preview-stream/ws"
        components.queryItems = [
          URLQueryItem(name: "threadId", value: threadId), URLQueryItem(name: "tabId", value: tabId),
          URLQueryItem(name: "maxWidth", value: "2560"), URLQueryItem(name: "maxHeight", value: "1600"),
          URLQueryItem(name: "wsTicket", value: ticket),
        ]
        let socket = URLSession.shared.webSocketTask(with: components.url!)
        socket.maximumMessageSize = 32 * 1024 * 1024
        socket.resume()
        self.socket = socket
        try await withTaskCancellationHandler {
          while true {
            let message: URLSessionWebSocketTask.Message
            do { message = try await socket.receive() } catch {
              closeCode = socket.closeCode.rawValue
              throw error
            }
            switch message {
            case .data(let data):
              failures = 0
              if let source = CGImageSourceCreateWithData(data as CFData, nil) {
                frame = CGImageSourceCreateImageAtIndex(source, 0, nil)
              }
              status = nil
              try await socket.send(.string(#"{"type":"ack"}"#))
            case .string(let text):
              if let value = try? JSON.parse(text) { handle(value) }
            @unknown default: break
            }
          }
        } onCancel: {
          socket.cancel(with: .goingAway, reason: nil)
        }
      } catch {
        socket = nil
        controller = nil
        if Task.isCancelled { return }
        if closeCode == 4404 {
          status = "This tab closed."
          return
        }
        status = closeCode == 4503 ? "The server's browser needs host setup (`npx t3 browser setup`)." : "Reconnecting…"
        try? await Task.sleep(for: .milliseconds(min(500 << min(failures, 5), 10_000)))
        failures += 1
      }
    }
  }

  private func handle(_ value: JSON) {
    switch value["type"]?.string {
    case "control":
      controller = value["controller"]?.string
      canOperate = value["canOperate"]?.bool == true
      dialog = value["dialog"].flatMap { $0.isNull ? nil : $0 }
    case "viewport":
      if let width = value["width"]?.number, let height = value["height"]?.number { page = CGSize(width: width, height: height) }
    case "clipboard":
      if let text = value["clipboard"]?.string ?? value["text"]?.string {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
      }
    case "popup": popup = value["tabId"]?.string
    default: break
    }
  }

  /// Everything but taking control and answering dialogs needs control.
  func send(_ input: JSON) {
    let type = input["type"]?.string
    guard controlling || type == "takeControl" || type == "dialog", let socket else { return }
    socket.send(.string(input.serialized())) { _ in }
  }
}

struct ServerTabView: View {
  let model: PreviewModel
  let tab: JSON
  @State private var stream = ServerTabStream()
  @State private var address = ""
  @State private var promptText = ""
  @FocusState private var addressFocused: Bool

  private var tabId: String { tab["tabId"]?.string ?? "" }

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 6) {
        Button { stream.send(["type": "history", "delta": -1]) } label: { Image(systemName: "chevron.left") }
          .disabled(!stream.controlling || tab["canGoBack"]?.bool != true)
          .accessibilityLabel("Back")
        Button { stream.send(["type": "history", "delta": 1]) } label: { Image(systemName: "chevron.right") }
          .disabled(!stream.controlling || tab["canGoForward"]?.bool != true)
          .accessibilityLabel("Forward")
        Button { stream.send(["type": "reload"]) } label: { Image(systemName: "arrow.clockwise") }.disabled(!stream.controlling)
          .accessibilityLabel("Reload")
        TextField("URL", text: $address)
          .textFieldStyle(.roundedBorder)
          .disabled(!stream.controlling)
          .focused($addressFocused)
          .onSubmit { if let url = Preview.normalize(address) { stream.send(["type": "navigate", "url": .string(url)]) } }
        controlButton
        PreviewViewMenu(
          zoom: tab["zoomFactor"]?.number ?? 1, appearance: tab["colorScheme"]?.string ?? "system", viewport: tab["viewport"],
          setZoom: { zoom in adjust(Preview.adjust(threadId: model.threadId, tabId: tabId, zoomFactor: zoom)) },
          setAppearance: { scheme in adjust(Preview.adjust(threadId: model.threadId, tabId: tabId, colorScheme: scheme)) },
          setViewport: { viewport in
            Task { await model.call("preview.resize", Preview.resize(threadId: model.threadId, tabId: tabId, viewport: viewport)) }
          },
          hardReload: { adjust(Preview.adjust(threadId: model.threadId, tabId: tabId, hardReload: true)) },
          clear: { kind in adjust(Preview.adjust(threadId: model.threadId, tabId: tabId, clear: kind)) })
      }
      .buttonStyle(.borderless)
      .padding(6)
      if let dialog = stream.dialog { dialogBar(dialog) }
      ZStack {
        Color(nsColor: .windowBackgroundColor)
        StreamCanvas(stream: stream)
        if let status = stream.status {
          Text(status).font(.caption).foregroundStyle(.secondary).padding(6).background(.bar, in: .rect(cornerRadius: 6))
        }
      }
    }
    .onAppear { address = tab["navStatus"]?["url"]?.string ?? "" }
    .onChange(of: tab["navStatus"]?["url"]?.string) { _, url in address = url ?? "" }
    .onChange(of: stream.popup) { _, popup in if let popup { model.selected = popup } }
    .task { await stream.run(connection: model.connection, threadId: model.threadId, tabId: tabId) }
    .shortcutHandlers(
      PreviewViewMenu.handlers(
        zoom: tab["zoomFactor"]?.number ?? 1,
        setZoom: { zoom in adjust(Preview.adjust(threadId: model.threadId, tabId: tabId, zoomFactor: zoom)) },
        reload: { stream.send(["type": "reload"]) }, focusURL: { addressFocused = true }))
  }

  private var controlButton: some View {
    let label: String =
      switch stream.controller {
      case "you": "Release control"
      case "agent": "Take control from agent"
      case "another-viewer": "Another viewer has control"
      default: "Take control"
      }
    return Button {
      stream.send(["type": .string(stream.controlling ? "releaseControl" : "takeControl")])
    } label: {
      Image(systemName: stream.controlling ? "hand.raised.slash" : "hand.point.up.left")
        .foregroundStyle(stream.controlling ? Theme.primary : .primary)
    }
    .help(label)
    .accessibilityLabel(label)
    .disabled(!stream.canOperate || stream.controller == "another-viewer")
  }

  private func dialogBar(_ dialog: JSON) -> some View {
    HStack(spacing: 6) {
      Text(dialog["message"]?.string ?? "").font(.caption).lineLimit(3)
      if dialog["type"]?.string == "prompt" {
        TextField(dialog["defaultValue"]?.string ?? "", text: $promptText).textFieldStyle(.roundedBorder)
      }
      Spacer()
      if dialog["type"]?.string != "alert" {
        Button("Cancel") { stream.send(["type": "dialog", "accept": false]) }
      }
      Button("OK") {
        var answer: [String: JSON] = ["type": "dialog", "accept": true]
        if dialog["type"]?.string == "prompt" { answer["promptText"] = .string(promptText) }
        stream.send(.object(answer))
        promptText = ""
      }
    }
    .controlSize(.small)
    .padding(6)
    .background(.bar)
  }

  private func adjust(_ payload: JSON) {
    Task { await model.call("preview.adjust", payload) }
  }
}

/// Draws the frames and turns pointer, wheel and key events into stream input
/// while this client holds control (ServerBrowserSurface.tsx).
private struct StreamCanvas: NSViewRepresentable {
  let stream: ServerTabStream

  func makeNSView(context: Context) -> CanvasView {
    let view = CanvasView()
    view.stream = stream
    return view
  }

  func updateNSView(_ view: CanvasView, context: Context) {
    view.layer?.contents = stream.frame
    view.page = stream.page
    view.controlling = stream.controlling
  }

  final class CanvasView: NSView {
    weak var stream: ServerTabStream?
    var page: CGSize?
    var controlling = false {
      didSet {
        guard controlling != oldValue else { return }
        if controlling { sendResize() }
        window?.invalidateCursorRects(for: self)
      }
    }
    private var clicks = (count: 0, at: Date.distantPast, button: "")
    private var tracking: NSTrackingArea?

    override init(frame: NSRect) {
      super.init(frame: frame)
      wantsLayer = true
      layer?.contentsGravity = .resizeAspect
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { controlling }

    override func updateTrackingAreas() {
      super.updateTrackingAreas()
      if let tracking { removeTrackingArea(tracking) }
      let area = NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self)
      addTrackingArea(area)
      tracking = area
    }

    override func setFrameSize(_ size: NSSize) {
      super.setFrameSize(size)
      if controlling { sendResize() }
    }

    /// Fill mode follows the panel; fixed viewports ignore it on the server.
    private func sendResize() {
      guard bounds.width >= 100, bounds.height >= 100 else { return }
      send([
        "type": "resize", "width": .number(min(3840, bounds.width.rounded())), "height": .number(min(2160, bounds.height.rounded())),
      ])
    }

    private func send(_ input: JSON) {
      MainActor.assumeIsolated { stream?.send(input) }
    }

    /// View point → page CSS px through the aspect-fit frame.
    private func pagePoint(_ event: NSEvent) -> (Double, Double)? {
      guard let page, page.width > 0, page.height > 0 else { return nil }
      let point = convert(event.locationInWindow, from: nil)
      let scale = min(bounds.width / page.width, bounds.height / page.height)
      let origin = CGPoint(x: (bounds.width - page.width * scale) / 2, y: (bounds.height - page.height * scale) / 2)
      let x = (point.x - origin.x) / scale
      let y = (point.y - origin.y) / scale
      guard x >= 0, y >= 0, x <= page.width, y <= page.height else { return nil }
      return (Double(x), Double(y))
    }

    /// `previewStreamModifiers`: Alt 1, Ctrl 2, Meta 4, Shift 8.
    private static func modifiers(_ flags: NSEvent.ModifierFlags) -> Double {
      var bits = 0
      if flags.contains(.option) { bits |= 1 }
      if flags.contains(.control) { bits |= 2 }
      if flags.contains(.command) { bits |= 4 }
      if flags.contains(.shift) { bits |= 8 }
      return Double(bits)
    }

    private func mouse(_ action: String, _ event: NSEvent, button: String, buttons: Int) {
      guard controlling, let (x, y) = pagePoint(event) else { return }
      var count = 1
      if action == "down" {
        let now = Date()
        count = clicks.button == button && now.timeIntervalSince(clicks.at) < 0.5 ? clicks.count + 1 : 1
        clicks = (count, now, button)
      } else if action == "up" {
        count = clicks.count
      }
      send([
        "type": "mouse", "action": .string(action), "x": .number(x), "y": .number(y), "button": .string(button),
        "buttons": .number(Double(buttons)), "clickCount": .number(Double(action == "move" ? 0 : count)),
        "modifiers": .number(Self.modifiers(event.modifierFlags)),
      ])
    }

    override func mouseDown(with event: NSEvent) {
      window?.makeFirstResponder(self)
      mouse("down", event, button: "left", buttons: 1)
    }
    override func mouseUp(with event: NSEvent) { mouse("up", event, button: "left", buttons: 0) }
    override func mouseDragged(with event: NSEvent) { mouse("move", event, button: "none", buttons: 1) }
    override func mouseMoved(with event: NSEvent) { mouse("move", event, button: "none", buttons: 0) }
    override func rightMouseDown(with event: NSEvent) { mouse("down", event, button: "right", buttons: 2) }
    override func rightMouseUp(with event: NSEvent) { mouse("up", event, button: "right", buttons: 0) }
    override func otherMouseDown(with event: NSEvent) { mouse("down", event, button: "middle", buttons: 4) }
    override func otherMouseUp(with event: NSEvent) { mouse("up", event, button: "middle", buttons: 0) }

    override func scrollWheel(with event: NSEvent) {
      guard controlling, let (x, y) = pagePoint(event) else { return }
      // Trackpads report points; wheels report lines of about 40 px.
      let unit = event.hasPreciseScrollingDeltas ? 1.0 : 40.0
      send([
        "type": "wheel", "x": .number(x), "y": .number(y), "deltaX": .number(-event.scrollingDeltaX * unit),
        "deltaY": .number(-event.scrollingDeltaY * unit), "modifiers": .number(Self.modifiers(event.modifierFlags)),
      ])
    }

    override func keyDown(with event: NSEvent) { key("down", event) }
    override func keyUp(with event: NSEvent) { key("up", event) }

    /// ⌘V pastes as text; other ⌘ shortcuts the page understands go to it.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
      guard controlling, window?.firstResponder === self, event.modifierFlags.contains(.command) else {
        return super.performKeyEquivalent(with: event)
      }
      switch event.charactersIgnoringModifiers?.lowercased() {
      case "v":
        if let text = NSPasteboard.general.string(forType: .string) { send(["type": "text", "text": .string(String(text.prefix(10_000)))]) }
        return true
      case "c", "x", "a", "z":
        key("down", event)
        key("up", event)
        return true
      default:
        return super.performKeyEquivalent(with: event)
      }
    }

    private func key(_ action: String, _ event: NSEvent) {
      guard controlling else { return }
      let (key, code, keyCode) = Self.domKey(event)
      var input: [String: JSON] = [
        "type": "key", "action": .string(action), "key": .string(key), "code": .string(code),
        "modifiers": .number(Self.modifiers(event.modifierFlags)),
      ]
      if let keyCode { input["keyCode"] = .number(Double(keyCode)) }
      let printable = key.count == 1 && event.modifierFlags.intersection([.command, .control]).isEmpty
      if action == "down", printable { input["text"] = .string(key) }
      send(.object(input))
    }

    /// NSEvent → DOM `key`, `code` and Windows virtual key code.
    static func domKey(_ event: NSEvent) -> (String, String, Int?) {
      let special: [UInt16: (String, String, Int)] = [
        36: ("Enter", "Enter", 13), 76: ("Enter", "NumpadEnter", 13), 51: ("Backspace", "Backspace", 8),
        117: ("Delete", "Delete", 46), 48: ("Tab", "Tab", 9), 53: ("Escape", "Escape", 27), 49: (" ", "Space", 32),
        123: ("ArrowLeft", "ArrowLeft", 37), 124: ("ArrowRight", "ArrowRight", 39), 125: ("ArrowDown", "ArrowDown", 40),
        126: ("ArrowUp", "ArrowUp", 38), 115: ("Home", "Home", 36), 119: ("End", "End", 35), 116: ("PageUp", "PageUp", 33),
        121: ("PageDown", "PageDown", 34),
      ]
      if let known = special[event.keyCode] { return known }
      let key = event.characters ?? ""
      let base = (event.charactersIgnoringModifiers ?? "").uppercased()
      guard let scalar = base.unicodeScalars.first, base.count == 1 else { return (key, "", nil) }
      if CharacterSet.uppercaseLetters.contains(scalar) { return (key, "Key\(base)", Int(scalar.value)) }
      if CharacterSet.decimalDigits.contains(scalar) { return (key, "Digit\(base)", Int(scalar.value)) }
      return (key, "", nil)
    }
  }
}
