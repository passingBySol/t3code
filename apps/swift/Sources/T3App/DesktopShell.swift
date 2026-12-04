import AppKit
import CryptoKit
import T3Core

/// What apps/desktop adds around the web UI on macOS: deep links, window
/// capture, hold-to-quit and the `t3 app` control socket. Owns no UI state;
/// it routes into `AppState`.
@MainActor
final class DesktopShell: NSObject {
  static let shared = DesktopShell()
  private(set) var state: AppState?
  private var pendingLinks: [URL] = []
  private var controlSocket: AppControlSocket?

  func attach(_ state: AppState) {
    self.state = state
    SnapShotService.shared.prepareTarget = { [weak self] in self?.ensureComposer() }
    SnapShotService.shared.configure()
    QuitShortcut.shared.install()
    controlSocket = AppControlSocket.start { [weak self] path in
      await self?.openWorkspace(path) ?? .failure(.init(code: "renderer-unavailable", message: "T3 Code is shutting down."))
    }
    // Scripted runs (T3_PAIRING_URL) never touch saved servers.
    if Debug.environment["T3_PAIRING_URL"] == nil { SshEnvironments.shared.restoreAll() }
    // `T3_OPEN_URL` and `T3_CAPTURE_AFTER=<seconds>` drive deep links and window capture in scripted checks.
    if let link = Debug.environment["T3_OPEN_URL"].flatMap(URL.init(string:)) { open(link) }
    if let delay = Double(Debug.environment["T3_CAPTURE_AFTER"] ?? "") {
      DispatchQueue.main.asyncAfter(deadline: .now() + delay) { SnapShotService.shared.capture() }
    }
  }

  /// A raw Apple Event handler: SwiftUI's onOpenURL would open a second window.
  func registerURLHandler() {
    NSAppleEventManager.shared().setEventHandler(
      self, andSelector: #selector(handleURLEvent(_:reply:)),
      forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
  }

  func shutdown() {
    controlSocket?.stop()
    SshEnvironments.shared.stopAll()
  }

  @objc private func handleURLEvent(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
    guard let text = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue, let url = URL(string: text)
    else { return }
    open(url)
  }

  /// A capture lands in the thread or draft on screen, or a new draft in the
  /// current project.
  private func ensureComposer() {
    guard let model = state?.current, model.thread == nil, model.draftProjectId == nil,
      let project = model.sections.first?.id
    else { return }
    model.startDraft(projectId: project)
  }

  // MARK: Deep links (packages/shared/src/promptLinks.ts)

  func open(_ url: URL) {
    guard let state, state.current?.phase == .live else {
      pendingLinks.append(url)
      scheduleFlush()
      return
    }
    NSApplication.shared.activate()
    guard let link = PromptLink(url) else { return }
    switch link {
    case .failure(let message):
      state.current?.actionError = message
    case .newThread(let prompt, let repository):
      let target =
        repository.flatMap { repo in
          state.environments.lazy.compactMap { model in model.projectId(matching: repo).map { (model, $0) } }.first
        } ?? state.current.flatMap { model in model.sections.first.map { (model, $0.id) } }
      guard let (model, projectId) = target else { return }
      model.startDraft(projectId: projectId)
      ComposerInbox.deliver(text: prompt)
    case .thread(let environmentId, let threadId, let prompt):
      let model = state.environments.first { $0.config["environment"]?["environmentId"]?.string == environmentId }
      guard let model else {
        state.current?.actionError = "This link is for a server T3 Code is not connected to."
        return
      }
      model.open(threadId: threadId)
      if let prompt { ComposerInbox.deliver(text: prompt) }
    }
  }

  /// Links can arrive before a server is connected (a cold launch from a
  /// link); they wait up to a minute for one.
  private var flushScheduled = false
  private func scheduleFlush(attempt: Int = 0) {
    guard !flushScheduled else { return }
    flushScheduled = true
    Task {
      try? await Task.sleep(for: .seconds(1))
      flushScheduled = false
      guard !pendingLinks.isEmpty else { return }
      if state?.current?.phase == .live || attempt >= 60 {
        let links = pendingLinks
        pendingLinks = []
        if state?.current?.phase == .live { links.forEach(open) }
      } else {
        scheduleFlush(attempt: attempt + 1)
      }
    }
  }

  // MARK: `t3 app [path]` (packages/contracts/src/desktopAppActivation.ts)

  private func openWorkspace(_ path: String) async -> Result<String, AppControlSocket.Failure> {
    guard let model = state?.environments.first(where: { $0.serverIsLocal && $0.phase == .live }) else {
      return .failure(.init(code: "environment-unavailable", message: "T3 Code is not connected to a server on this Mac."))
    }
    NSApplication.shared.activate()
    let normalize = { (value: String) in URL(fileURLWithPath: value).standardizedFileURL.path }
    let root = normalize(path)
    let existing = model.snapshot?["projects"]?.array?.first {
      ($0["deletedAt"] ?? .null).isNull && normalize($0["workspaceRoot"]?.string ?? "/") == root
    }
    var projectId = existing?.id
    if projectId == nil {
      let id = UUID().uuidString.lowercased()
      let created = await model.mutateProject([
        "type": "project.create", "projectId": .string(id),
        "title": .string(URL(fileURLWithPath: path).lastPathComponent), "workspaceRoot": .string(path),
      ])
      guard created else {
        return .failure(.init(code: "project-create-failed", message: model.actionError ?? "T3 Code could not add the project."))
      }
      projectId = id
    }
    model.startDraft(projectId: projectId!)
    return .success(projectId!)
  }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
  func applicationWillFinishLaunching(_ notification: Notification) {
    MainActor.assumeIsolated { DesktopShell.shared.registerURLHandler() }
  }

  func applicationWillTerminate(_ notification: Notification) {
    MainActor.assumeIsolated { DesktopShell.shared.shutdown() }
  }
}

extension AppModel {
  /// The project whose repository is `owner/name` (RepositoryIdentity).
  func projectId(matching repository: (owner: String, name: String)) -> String? {
    snapshot?["projects"]?.array?.first { project in
      guard (project["deletedAt"] ?? .null).isNull, let identity = project["repositoryIdentity"], !identity.isNull
      else { return false }
      let origin = identity["origin"].flatMap { $0.isNull ? nil : $0 } ?? identity
      return origin["owner"]?.string?.lowercased() == repository.owner.lowercased()
        && origin["name"]?.string?.lowercased() == repository.name.lowercased()
    }?.id
  }
}

/// `t3code://new?prompt=…&repo=owner/name`, `t3code://threads/<env>/<thread>?prompt=…`
/// and the hosted `https://app.t3.codes/new?prompt=…` form.
enum PromptLink {
  case newThread(prompt: String, repository: (owner: String, name: String)?)
  case thread(environmentId: String, threadId: String, prompt: String?)
  case failure(String)

  static let maxPromptLength = 8_000

  init?(_ url: URL) {
    guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false), let scheme = url.scheme
    else { return nil }
    let items = components.queryItems ?? []
    let query = { (name: String) in items.first { $0.name == name }?.value }
    let segments: [String]
    if scheme.hasPrefix("t3code") {
      segments = ([url.host ?? ""] + url.pathComponents.filter { $0 != "/" }).filter { !$0.isEmpty }
    } else if ["http", "https"].contains(scheme), url.host == "app.t3.codes" {
      segments = url.pathComponents.filter { $0 != "/" }
    } else {
      return nil
    }
    var prompt: String?
    if let raw = query("prompt") {
      guard raw.count <= Self.maxPromptLength else {
        self = .failure("This prompt is longer than 8,000 characters, so T3 Code did not open it.")
        return
      }
      let (text, hidden) = Self.sanitize(raw)
      if text.isEmpty, hidden > 0 {
        self = .failure("This prompt had only hidden characters, so it may be malicious. T3 Code did not open it.")
        return
      }
      prompt = text.isEmpty ? nil : text
    }
    if segments == ["new"] {
      guard let prompt else {
        self = .failure("This link has no prompt.")
        return
      }
      let repository = query("repo").flatMap { value -> (owner: String, name: String)? in
        let parts = value.replacingOccurrences(of: "https://github.com/", with: "").split(separator: "/")
        guard parts.count == 2 else { return nil }
        let name = String(parts[1])
        return (String(parts[0]), name.hasSuffix(".git") ? String(name.dropLast(4)) : name)
      }
      self = .newThread(prompt: prompt, repository: repository)
    } else if segments.count == 3, segments[0] == "threads" {
      self = .thread(environmentId: segments[1], threadId: segments[2], prompt: prompt)
    } else if segments.count == 2, scheme.hasPrefix("http"), prompt != nil {
      self = .thread(environmentId: segments[0], threadId: segments[1], prompt: prompt)
    } else {
      return nil
    }
  }

  /// Drops invisible and control characters a reader of the draft cannot see.
  static func sanitize(_ raw: String) -> (text: String, hidden: Int) {
    var hidden = 0
    var scalars = String.UnicodeScalarView()
    for scalar in raw.replacingOccurrences(of: "\r\n", with: "\n").unicodeScalars {
      let invisible =
        scalar.properties.generalCategory == .format && scalar.value != 0x200D
        || (scalar.properties.generalCategory == .control && scalar != "\n" && scalar != "\t")
        || (0xE0000...0xE0FFF).contains(scalar.value) || (0xFE00...0xFE0E).contains(scalar.value)
      if invisible { hidden += 1 } else { scalars.append(scalar) }
    }
    return (String(scalars).trimmingCharacters(in: .whitespacesAndNewlines), hidden)
  }
}

/// The desktop app control socket `t3 app` talks to: one JSON request line in,
/// one JSON response line out (apps/desktop/src/app/DesktopAppActivation.ts).
final class AppControlSocket: @unchecked Sendable {
  struct Failure: Error {
    let code: String
    let message: String
  }

  typealias Handler = @MainActor (String) async -> Result<String, Failure>

  private let fd: Int32
  private let path: String
  private let source: DispatchSourceRead
  private let handler: Handler

  /// packages/shared/src/desktopAppControl.ts: `$TMPDIR/t3code-<uid>/<sha256(stateDir)[:12]>.sock`.
  static var address: (directory: String, path: String) {
    let environment = ProcessInfo.processInfo.environment
    let home = environment["T3CODE_HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? NSHomeDirectory() + "/.t3"
    let stateDir = URL(fileURLWithPath: home).standardizedFileURL.path + "/userdata"
    let hash = SHA256.hash(data: Data(stateDir.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    var temp = environment["TMPDIR"] ?? "/tmp"
    while temp.count > 1, temp.hasSuffix("/") { temp.removeLast() }
    let directory = "\(temp)/t3code-\(getuid())"
    return (directory, "\(directory)/\(hash).sock")
  }

  @MainActor static func start(_ handler: @escaping Handler) -> AppControlSocket? {
    let (directory, path) = address
    try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    // Never take over a live socket: the Electron app may be running on the same T3 home.
    if FileManager.default.fileExists(atPath: path) {
      if canConnect(path) {
        Debug.trace("control socket \(path) is in use; `t3 app` goes to the other app")
        return nil
      }
      unlink(path)
    }
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0, var addr = unixAddress(path) else { return nil }
    let bound = withUnsafePointer(to: &addr) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    guard bound == 0, listen(fd, 8) == 0 else {
      close(fd)
      return nil
    }
    chmod(path, 0o600)
    return AppControlSocket(fd: fd, path: path, handler: handler)
  }

  private init(fd: Int32, path: String, handler: @escaping Handler) {
    self.fd = fd
    self.path = path
    self.handler = handler
    source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global(qos: .utility))
    source.setEventHandler { [weak self] in self?.accept() }
    // Only after the source lets go of the fd; closing it first races an in-flight accept.
    source.setCancelHandler {
      close(fd)
      unlink(path)
    }
    source.resume()
  }

  func stop() { source.cancel() }

  private static func unixAddress(_ path: String) -> sockaddr_un? {
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
    withUnsafeMutableBytes(of: &addr.sun_path) { buffer in
      for (index, byte) in bytes.enumerated() { buffer[index] = byte }
    }
    return addr
  }

  private static func canConnect(_ path: String) -> Bool {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    defer { close(fd) }
    guard var addr = unixAddress(path) else { return false }
    return withUnsafePointer(to: &addr) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    } == 0
  }

  private func accept() {
    let client = Darwin.accept(fd, nil, nil)
    guard client >= 0 else { return }
    var timeout = timeval(tv_sec: 5, tv_usec: 0)
    setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while !data.contains(0x0A), data.count < 65_536 {
      let count = read(client, &buffer, buffer.count)
      if count <= 0 { break }
      data.append(contentsOf: buffer[0..<count])
    }
    let request = try? JSON.parse(data.prefix { $0 != 0x0A })
    let handler = handler
    Task { @MainActor in
      let response = await Self.respond(to: request, handler: handler)
      let line = Data((response.serialized() + "\n").utf8)
      line.withUnsafeBytes { _ = write(client, $0.baseAddress, line.count) }
      close(client)
    }
  }

  @MainActor private static func respond(to request: JSON?, handler: Handler) async -> JSON {
    let requestId = request?["requestId"]?.string ?? "unknown"
    func failure(_ code: String, _ message: String) -> JSON {
      ["version": 1, "requestId": .string(requestId), "ok": false, "code": .string(code), "message": .string(message)]
    }
    guard let request, request["version"]?.number == 1, request["type"]?.string == "open-workspace",
      let root = request["workspaceRoot"]?.string, !root.isEmpty
    else { return failure("invalid-request", "T3 Code did not understand the request.") }
    guard request["platform"]?.string == "darwin" else {
      return failure("platform-mismatch", "This T3 Code app runs on macOS.")
    }
    switch await handler(root) {
    case .success(let projectId):
      // Swift drafts have no thread id until the first message; the CLI only reports success.
      return [
        "version": 1, "requestId": .string(requestId), "ok": true, "projectId": .string(projectId),
        "threadId": .string(UUID().uuidString.lowercased()),
      ]
    case .failure(let error):
      return failure(error.code, error.message)
    }
  }
}
