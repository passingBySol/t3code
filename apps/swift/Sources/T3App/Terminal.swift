import SwiftTerm
import SwiftUI
import T3Core
import T3Net

/// One shell (`terminal.attach` / `write` / `resize` / `clear` / `restart` /
/// `close`), emulated by SwiftTerm so full-screen TUIs work.
@MainActor @Observable
final class TerminalSession {
  let id: String
  var status = "starting"
  var error: String?

  /// Raw output since the last snapshot, replayed when a view attaches.
  @ObservationIgnored private var history = ""
  /// The attached emulator; output goes straight to it.
  @ObservationIgnored var sink: ((String) -> Void)? {
    didSet { sink?(Self.reset + history) }
  }
  /// The shell exited or the server closed it; the drawer closes its pane, as the web does.
  @ObservationIgnored var onExit: (() -> Void)?
  @ObservationIgnored let connection: RpcConnection
  @ObservationIgnored let threadId: String
  @ObservationIgnored let cwd: String
  @ObservationIgnored private let worktreePath: String?
  @ObservationIgnored private var task: Task<Void, Never>?
  /// Keystrokes and resizes, sent one at a time in order by `writer`.
  @ObservationIgnored private var outgoing: AsyncStream<Outgoing>.Continuation?
  @ObservationIgnored private var writer: Task<Void, Never>?
  @ObservationIgnored private var size = Size(cols: 120, rows: 32)
  @ObservationIgnored private var scriptedInput = false

  private struct Size: Equatable {
    var cols: Int
    var rows: Int
  }

  private enum Outgoing {
    case write(String)
    case resize(Size)
  }

  static let reset = "\u{1b}c"
  static let historyLimit = 1_000_000

  init(id: String, connection: RpcConnection, threadId: String, cwd: String, worktreePath: String?) {
    self.id = id
    self.connection = connection
    self.threadId = threadId
    self.cwd = cwd
    self.worktreePath = worktreePath
  }

  private var session: [String: JSON] { ["threadId": .string(threadId), "terminalId": .string(id)] }

  private var launch: [String: JSON] {
    var input = session
    input["cwd"] = .string(cwd)
    input["worktreePath"] = worktreePath.map(JSON.string) ?? .null
    input["cols"] = .number(Double(size.cols))
    input["rows"] = .number(Double(size.rows))
    return input
  }

  /// `resume` only reattaches: the server answers `closed` for a terminal
  /// closed earlier instead of launching it again, so a new pane must not set it.
  func start(resume: Bool) {
    stop()
    var input = launch
    input["restartIfNotRunning"] = true
    input["resume"] = .bool(resume)
    task = Task { [weak self, connection] in
      do {
        for try await events in connection.stream("terminal.attach", payload: .object(input)) {
          for event in events { self?.apply(event) }
        }
      } catch {
        if !Task.isCancelled, !(error is CancellationError) { self?.error = "\(error)" }
      }
    }
    let (stream, continuation) = AsyncStream<Outgoing>.makeStream()
    outgoing = continuation
    writer = Task { [weak self] in
      for await item in stream {
        guard let self else { return }
        switch item {
        case .write(let data): await write(data)
        case .resize(let size): await call("terminal.resize", resizeInput(size))
        }
      }
    }
  }

  func stop() {
    task?.cancel()
    outgoing?.finish()
    outgoing = nil
    writer?.cancel()
  }

  private func apply(_ event: JSON) {
    switch event["type"]?.string {
    case "snapshot", "started", "restarted":
      history = event["snapshot"]?["history"]?.string ?? ""
      sink?(Self.reset + history)
      status = event["snapshot"]?["status"]?.string ?? "running"
      // A shell that exited while detached comes back as an exited snapshot.
      if status == "exited" {
        onExit?()
        return
      }
      if let input = Debug.environment["T3_TERMINAL_INPUT"], !scriptedInput, id == "term-1" {
        scriptedInput = true
        Task { [weak self] in
          try? await Task.sleep(for: .seconds(1))
          self?.send(input.replacingOccurrences(of: "\\r", with: "\r"))
        }
      }
    case "output":
      let data = event["data"]?.string ?? ""
      history += data
      if history.utf8.count > Self.historyLimit { history = String(history.suffix(Self.historyLimit / 2)) }
      sink?(data)
    case "cleared":
      history = ""
      sink?(Self.reset)
    case "exited", "closed":
      status = event["type"]?.string ?? ""
      onExit?()
    case "error": error = event["message"]?.string
    default: return
    }
  }

  /// Queues a keystroke behind earlier ones.
  func send(_ data: String) {
    guard !data.isEmpty else { return }
    outgoing?.yield(.write(data))
  }

  func resize(cols: Int, rows: Int) {
    let next = Size(cols: cols, rows: rows)
    guard cols >= 20, rows >= 4, next != size else { return }
    size = next
    outgoing?.yield(.resize(next))
  }

  private func resizeInput(_ size: Size) -> [String: JSON] {
    var input = session
    input["cols"] = .number(Double(size.cols))
    input["rows"] = .number(Double(size.rows))
    return input
  }

  func write(_ data: String) async {
    guard !data.isEmpty else { return }
    var input = session
    input["data"] = .string(data)
    await call("terminal.write", input)
  }

  func clear() async { await call("terminal.clear", session) }

  func restart() async { await call("terminal.restart", launch) }

  /// `deleteHistory`, falling back to `exit` like `useThreadTerminalActions`.
  func close() async {
    stop()
    var input = session
    input["deleteHistory"] = true
    do { _ = try await connection.call("terminal.close", payload: .object(input)) } catch { await write("exit\n") }
  }

  private func call(_ method: String, _ input: [String: JSON]) async {
    do {
      _ = try await connection.call(method, payload: .object(input))
      error = nil
    } catch is CancellationError {
      // Closing or restarting the pane cancels its writes; that is no failure.
    } catch {
      self.error = "\(error)"
    }
  }
}

/// A thread's terminal drawer: groups of up to four panes, side by side or
/// stacked (apps/web/src/terminalUiStateStore.ts). Only the active group shows.
/// The layout outlives the drawer being hidden; the shells live on the server.
@MainActor @Observable
final class TerminalModel {
  struct Group: Equatable {
    var id: String
    var ids: [String]
    var stacked = false
  }

  struct Layout {
    var groups: [Group] = []
    var active: String?
  }

  static let maxPerGroup = 4
  /// Per thread, while the app runs (the web persists it in localStorage).
  private static var layouts: [String: Layout] = [:]

  var groups: [Group] = []
  var active: String?
  var sessions: [String: TerminalSession] = [:]
  /// `subscribeTerminalMetadata`: label and running state per terminal.
  var summaries: [String: Summary] = [:]

  struct Summary: Equatable {
    var label: String
    var running: Bool
  }

  @ObservationIgnored private let connection: RpcConnection
  @ObservationIgnored let threadId: String
  @ObservationIgnored let cwd: String
  @ObservationIgnored private let worktreePath: String?
  /// Every terminal id the server knows for this thread, so new ids never collide.
  @ObservationIgnored private var serverIds: Set<String> = []

  init(connection: RpcConnection, threadId: String, cwd: String, worktreePath: String?) {
    self.connection = connection
    self.threadId = threadId
    self.cwd = cwd
    self.worktreePath = worktreePath
  }

  var activeGroup: Group? { groups.first { $0.ids.contains(active ?? "") } ?? groups.first }
  var allIds: [String] { groups.flatMap(\.ids) }

  func label(_ id: String) -> String {
    if let label = summaries[id]?.label, !label.isEmpty { return label }
    // `getTerminalLabel`: term-N → Terminal N.
    if id.hasPrefix("term-"), let number = Int(id.dropFirst(5).prefix { $0.isNumber }) { return "Terminal \(number)" }
    return "Terminal"
  }

  /// The drawer's lifetime: restores the layout, follows terminal metadata,
  /// and on cancellation detaches every shell and saves the layout.
  func run() async {
    if let saved = Self.layouts[threadId], !saved.groups.isEmpty, groups.isEmpty {
      groups = saved.groups
      active = saved.active
    }
    allIds.forEach { attach($0, resume: true) }
    do {
      for try await events in connection.stream("subscribeTerminalMetadata", payload: [:]) {
        for event in events { applyMetadata(event) }
      }
    } catch {}
    // The shells stay attached until the drawer goes away, even if metadata ended first.
    let (closed, continuation) = AsyncStream<Never>.makeStream()
    for await _ in closed {}
    continuation.finish()
    sessions.values.forEach { $0.stop() }
    sessions = [:]
    Self.layouts[threadId] = Layout(groups: groups, active: active)
  }

  private func applyMetadata(_ event: JSON) {
    func record(_ summary: JSON) {
      guard summary["threadId"]?.string == threadId, let id = summary["terminalId"]?.string else { return }
      serverIds.insert(id)
      summaries[id] = Summary(label: summary["label"]?.string ?? "", running: summary["hasRunningSubprocess"]?.bool == true)
    }
    switch event["type"]?.string {
    case "snapshot":
      let terminals = event["terminals"]?.array ?? []
      terminals.forEach(record)
      guard groups.isEmpty else { return }
      // First open this session: show the shells still running on the server.
      let live = terminals.filter {
        $0["threadId"]?.string == threadId && ["running", "starting"].contains($0["status"]?.string ?? "")
      }.compactMap { $0["terminalId"]?.string }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
      if live.isEmpty { newTerminal() } else { live.forEach { addGroup($0, resume: true) } }
      if Debug.environment["T3_TERMINAL_SPLIT"] != nil { split(stacked: false) }
    case "upsert": event["terminal"].map(record)
    case "remove":
      if event["threadId"]?.string == threadId, let id = event["terminalId"]?.string { summaries[id] = nil }
    default: break
    }
  }

  /// `nextTerminalId`: the lowest unused `term-N`.
  private func nextId() -> String {
    let used = serverIds.union(allIds)
    var number = 1
    while used.contains("term-\(number)") { number += 1 }
    return "term-\(number)"
  }

  /// A pane whose shell ended is closed like a user close (`onSessionExited`),
  /// so the server forgets it and the next new pane gets a fresh shell.
  private func attach(_ id: String, resume: Bool) {
    guard sessions[id] == nil else { return }
    let session = TerminalSession(id: id, connection: connection, threadId: threadId, cwd: cwd, worktreePath: worktreePath)
    session.onExit = { [weak self] in self?.end(id) }
    sessions[id] = session
    session.start(resume: resume)
  }

  private func addGroup(_ id: String, resume: Bool) {
    groups.append(Group(id: "group-\(id)", ids: [id]))
    active = id
    attach(id, resume: resume)
  }

  func newTerminal() {
    let id = nextId()
    serverIds.insert(id)
    addGroup(id, resume: false)
  }

  /// Inserts after the active pane; a no-op once the group holds four.
  func split(stacked: Bool) {
    guard let group = activeGroup, let index = groups.firstIndex(of: group) else { return newTerminal() }
    guard group.ids.count < Self.maxPerGroup else { return }
    let id = nextId()
    serverIds.insert(id)
    let position = (group.ids.firstIndex(of: active ?? "") ?? group.ids.count - 1) + 1
    groups[index].ids.insert(id, at: position)
    if group.ids.count == 1 { groups[index].stacked = stacked }
    active = id
    attach(id, resume: false)
  }

  /// The pane waiting on "Close terminal?"; the web asks before every close.
  var closing: String?

  func close(_ id: String) { closing = id }

  func confirmClose(_ id: String) {
    closing = nil
    end(id)
  }

  private func end(_ id: String) {
    let session = sessions[id]
    remove(id)
    Task { await session?.close() }
  }

  private func remove(_ id: String) {
    sessions[id]?.stop()
    sessions[id] = nil
    for index in groups.indices { groups[index].ids.removeAll { $0 == id } }
    groups.removeAll { $0.ids.isEmpty }
    if active == id { active = activeGroup?.ids.last ?? groups.last?.ids.last }
  }

  func activate(_ id: String) { active = id }

  /// URLs open in this thread's browser panel; paths open in the preferred editor.
  func open(link: String) {
    var target = link
    if target.hasPrefix("file://") { target = URL(string: target)?.path ?? target }
    if target.range(of: "^[a-zA-Z][a-zA-Z0-9+.-]*://", options: .regularExpression) != nil {
      NotificationCenter.default.post(name: .openInPreview, object: nil, userInfo: ["threadId": threadId, "url": target])
      return
    }
    let resolved = Self.resolvePath(target, cwd: cwd)
    Task { [connection] in
      var editor = UserDefaults.standard.string(forKey: "preferredEditor") ?? ""
      if editor.isEmpty {
        let config = try? await connection.call("server.getConfig", payload: [:])
        let editors = config?["availableEditors"]?.array?.compactMap(\.string) ?? []
        editor = editors.first { $0 != "file-manager" } ?? editors.first ?? ""
      }
      guard !editor.isEmpty else { return }
      _ = try? await connection.call("shell.openInEditor", payload: ["cwd": .string(resolved), "editor": .string(editor)])
    }
  }

  /// `resolvePathLinkTarget`: `~/` from the cwd's home, relative paths from the cwd; `:line:col` kept.
  static func resolvePath(_ link: String, cwd: String) -> String {
    if link.hasPrefix("/") { return link }
    if link.hasPrefix("~/") {
      let home = cwd.range(of: "^/(Users|home)/[^/]+", options: .regularExpression).map { String(cwd[$0]) }
      return home.map { $0 + link.dropFirst() } ?? link
    }
    var relative = Substring(link)
    while relative.hasPrefix("./") { relative = relative.dropFirst(2) }
    return (cwd.hasSuffix("/") ? cwd : cwd + "/") + relative
  }
}

extension Notification.Name {
  /// `userInfo`: `threadId`, `url`. The thread's `PreviewHost` opens it.
  static let openInPreview = Notification.Name("T3OpenInPreview")
}

struct TerminalPanel: View {
  let model: TerminalModel
  let close: () -> Void
  @AppStorage("terminalHeight") private var height: Double = 280
  /// The height while dragging; stored once the drag ends.
  @State private var liveHeight: Double?
  @State private var dragStart: Double?

  var body: some View {
    VStack(spacing: 0) {
      // Drag to resize, like the web drawer's top edge (min 180).
      Color.clear.frame(height: 5).contentShape(.rect)
        .pointerStyle(.rowResize)
        .gesture(DragGesture(coordinateSpace: .global).onChanged { drag in
          let start = dragStart ?? height
          dragStart = start
          liveHeight = min(max(180, start - drag.translation.height), 900)
        }.onEnded { _ in
          if let liveHeight { height = liveHeight }
          liveHeight = nil
          dragStart = nil
        })
      toolbar
      HStack(spacing: 0) {
        if model.allIds.count > 1 {
          TerminalList(model: model).frame(width: 170)
          Divider()
        }
        panes
      }
    }
    .frame(height: liveHeight ?? height)
    .background(TerminalTheme.background)
    .shortcutAnchor("terminal")
    .task { await model.run() }
    // Closing the last terminal hides the drawer, as on the web.
    .onChange(of: model.allIds.isEmpty) { _, empty in if empty { close() } }
    .alert(
      "Close terminal “\(model.closing.map(model.label) ?? "")”?",
      isPresented: Binding(get: { model.closing != nil }, set: { if !$0 { model.closing = nil } })
    ) {
      if let id = model.closing {
        Button("Close", role: .destructive) { model.confirmClose(id) }
      }
      Button("Cancel", role: .cancel) { model.closing = nil }
    } message: {
      Text("This stops the running process and clears its history.")
    }
  }

  private var toolbar: some View {
    let full = (model.activeGroup?.ids.count ?? 0) >= TerminalModel.maxPerGroup
    let suffix = full ? " (max 4 per group)" : ""
    return HStack(spacing: 6) {
      Text(model.active.map(model.label) ?? "Terminal").font(Theme.Text.xs.weight(.medium))
      if let active = model.active, let status = model.sessions[active]?.status, status != "running" {
        Text(status).font(Theme.Text.xxs).foregroundStyle(Theme.mutedForeground)
      }
      Spacer()
      Button("Split Terminal Horizontally", systemImage: "rectangle.split.2x1") { model.split(stacked: false) }
        .help("Split Terminal Horizontally (\(shortcut("terminal.split", "⌘D")))\(suffix)").disabled(full)
      Button("Split Terminal Vertically", systemImage: "rectangle.split.1x2") { model.split(stacked: true) }
        .help("Split Terminal Vertically (\(shortcut("terminal.splitVertical", "⇧⌘D")))\(suffix)").disabled(full)
      Button("New Terminal", systemImage: "plus") { model.newTerminal() }
        .help("New Terminal (\(shortcut("terminal.new", "⌘N")))")
      Button("Clear", systemImage: "eraser") { if let id = model.active { Task { await model.sessions[id]?.clear() } } }
        .help("Clear")
      Button("Restart", systemImage: "arrow.clockwise") { if let id = model.active { Task { await model.sessions[id]?.restart() } } }
        .help("Restart")
      Button("Close Terminal", systemImage: "trash") { if let id = model.active { model.close(id) } }
        .help("Close Terminal (\(shortcut("terminal.close", "⌘W")))")
      Button("Hide Terminal Drawer", systemImage: "xmark", action: close).help("Hide the terminal drawer")
    }
    .labelStyle(.iconOnly)
    .buttonStyle(.borderless)
    .font(.system(size: 12))
    .padding(.horizontal, 8).padding(.vertical, 3)
  }

  @ViewBuilder private var panes: some View {
    if let group = model.activeGroup {
      let layout = group.stacked ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
      layout {
        ForEach(Array(group.ids.enumerated()), id: \.element) { index, id in
          if index > 0 { Divider() }
          if let session = model.sessions[id] {
            VStack(spacing: 0) {
              EmulatorView(session: session, model: model, focused: id == model.active)
                .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
              if let error = session.error {
                Text(error).font(Theme.Text.xxs).foregroundStyle(Theme.error).lineLimit(2).padding(.horizontal, 6)
              }
            }
            .overlay { if group.ids.count > 1, id != model.active { Color.black.opacity(0.04).allowsHitTesting(false) } }
          }
        }
      }
    } else {
      ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
  }

  private func shortcut(_ command: String, _ fallback: String) -> String {
    Shortcuts.shared.label(command, when: ["terminalFocus"]) ?? fallback
  }
}

/// The drawer's left list once there is more than one terminal: groups, then panes.
private struct TerminalList: View {
  let model: TerminalModel

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 2) {
        ForEach(model.groups, id: \.id) { group in
          Text("\(group.ids.count == 1 ? "Single" : group.stacked ? "Stacked" : "Side by side") · \(group.ids.count)")
            .font(Theme.Text.xxs).foregroundStyle(Theme.mutedForeground).padding(.top, 6).padding(.horizontal, 8)
          ForEach(group.ids, id: \.self) { id in
            HStack(spacing: 6) {
              Button { model.activate(id) } label: {
                HStack(spacing: 6) {
                  Image(systemName: "terminal").accessibilityHidden(true)
                  Text(model.label(id)).lineLimit(1)
                  Spacer(minLength: 0)
                  if model.summaries[id]?.running == true {
                    Circle().fill(Color.teal).frame(width: 6, height: 6).help("Terminal process running")
                      .accessibilityLabel("Process running")
                  }
                }
                .contentShape(.rect)
              }
              .buttonStyle(.plain)
              .accessibilityAddTraits(id == model.active ? .isSelected : [])
              Button("Close \(model.label(id))", systemImage: "xmark") { model.close(id) }
                .labelStyle(.iconOnly).buttonStyle(.borderless).help("Close \(model.label(id))")
            }
            .font(Theme.Text.xs)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(id == model.active ? Theme.accent : .clear, in: .rect(cornerRadius: 5))
          }
        }
      }
      .padding(4)
    }
  }
}

/// The web terminal's palette (`terminalThemeFromApp`, apps/web/src/index.css).
enum TerminalTheme {
  static let background = Theme.background
  static let light: [UInt32] = [
    0x000000, 0xCD3131, 0x107C10, 0x949800, 0x0451A5, 0xBC05BC, 0x0598BC, 0x555555,
    0x666666, 0xCD3131, 0x14CE14, 0xB5BA00, 0x0451A5, 0xBC05BC, 0x0598BC, 0xA5A5A5,
  ]
  static let dark: [UInt32] = [
    0x000000, 0xCD3131, 0x0DBC79, 0xE5E510, 0x2472C8, 0xBC3FBC, 0x11A8CD, 0xE5E5E5,
    0x666666, 0xF14C4C, 0x23D18B, 0xF5F543, 0x3B8EEA, 0xD670D6, 0x29B8DB, 0xE5E5E5,
  ]

  static func apply(to view: SwiftTerm.TerminalView) {
    let dark = view.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    view.installColors((dark ? Self.dark : Self.light).map(Self.color))
    view.nativeBackgroundColor = NSColor(hex: dark ? 0x0A0A0A : 0xFCFCFC)
    view.nativeForegroundColor = NSColor(hex: dark ? 0xF5F5F5 : 0x27272A)
    view.caretColor = dark ? NSColor(hex: 0xB4CBFF) : NSColor(hex: 0x26384E)
    view.selectedTextBackgroundColor = dark ? NSColor(hex: 0xB4CBFF, alpha: 0.25) : NSColor(hex: 0x253F63, alpha: 0.2)
  }

  private static func color(_ rgb: UInt32) -> SwiftTerm.Color {
    func channel(_ shift: UInt32) -> UInt16 { UInt16((rgb >> shift) & 0xFF) * 257 }
    return SwiftTerm.Color(red: channel(16), green: channel(8), blue: channel(0))
  }
}

/// Prompt glyphs (powerline, Nerd Font icons) live in the private use area, which
/// no system font covers; the web lists the usual Nerd Fonts after SF Mono
/// (ghostty/surface.ts `TERMINAL_GLYPH_FALLBACKS`).
enum TerminalFont {
  /// Full Nerd Fonts, web order, Mono variants first so icons keep one cell.
  private static let full = [
    "JetBrainsMono Nerd Font Mono", "JetBrainsMono Nerd Font", "JetBrainsMono NF", "FiraCode Nerd Font Mono",
    "FiraCode Nerd Font", "Hack Nerd Font Mono", "Hack Nerd Font", "MesloLGS Nerd Font Mono", "MesloLGS NF",
    "CaskaydiaCove Nerd Font Mono", "CaskaydiaCove Nerd Font",
  ]
  /// Glyph-only fonts, usable only as a fallback after SF Mono.
  private static let symbols = ["Symbols Nerd Font Mono", "Symbols Nerd Font", "PowerlineSymbols"]

  static func make(size: CGFloat) -> NSFont {
    let families = NSFontManager.shared.availableFontFamilies
    let installed = Set(families)
    // A full Nerd Font is the face itself: SwiftTerm derives bold and italic
    // without the cascade list, so a fallback would cover regular text only.
    let nerd = full.first(where: installed.contains)
      ?? families.first { $0.hasSuffix("Nerd Font Mono") && !$0.hasPrefix("Symbols") }
    if let nerd, let font = NSFontManager.shared.font(withFamily: nerd, traits: [], weight: 5, size: size) {
      return font
    }
    let base = NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
    let cascade = symbols.filter(installed.contains).map { NSFontDescriptor(fontAttributes: [.family: $0]) }
    guard !cascade.isEmpty else { return base }
    return NSFont(descriptor: base.fontDescriptor.addingAttributes([.cascadeList: cascade]), size: size) ?? base
  }
}

private extension NSColor {
  convenience init(hex: UInt32, alpha: CGFloat = 1) {
    self.init(
      srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
      blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
  }
}

/// SwiftTerm plus the web terminal's key handling (apps/web/src/keybindings.ts).
/// Drawer commands (split, new, close) reach `Shortcuts` before this view.
final class T3TerminalView: SwiftTerm.TerminalView {

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    TerminalTheme.apply(to: self)
  }

  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    guard window?.firstResponder === self else { return super.performKeyEquivalent(with: event) }
    let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
    switch (flags, event.keyCode) {
    case ([.command], 40): send(txt: "\u{0c}")  // ⌘K clears like Ctrl+L
    case ([.command], 123): send(txt: "\u{01}")  // ⌘← line start
    case ([.command], 124): send(txt: "\u{05}")  // ⌘→ line end
    case ([.command], 51): send(txt: "\u{15}")  // ⌘⌫ delete to line start
    case ([.command], 8): copy(self)
    case ([.command], 9): paste(self)
    case ([.command], 0): selectAll(self)
    // ⌥←/⌥→ move by word (ESC b / ESC f), whatever the shell's keymap.
    case ([.option], 123): send(txt: "\u{1b}b")
    case ([.option], 124): send(txt: "\u{1b}f")
    default: return super.performKeyEquivalent(with: event)
    }
    return true
  }
}

/// One pane: keystrokes go to `terminal.write`, size to `terminal.resize`.
struct EmulatorView: NSViewRepresentable {
  let session: TerminalSession
  let model: TerminalModel
  let focused: Bool

  func makeNSView(context: Context) -> T3TerminalView {
    // A zero frame would start a 1×1 terminal and resize the server's shell to it.
    let view = T3TerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 230))
    view.font = TerminalFont.make(size: 13)
    TerminalTheme.apply(to: view)
    view.changeScrollback(10_000)
    view.optionAsMetaKey = true
    view.setContentHuggingPriority(.defaultLow, for: .horizontal)
    view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    view.terminalDelegate = context.coordinator
    session.sink = { [weak view] text in view?.feed(text: text) }
    return view
  }

  /// Takes focus only when this pane becomes the active one, so clicks
  /// elsewhere (the composer, a find field) keep theirs on later updates.
  func updateNSView(_ view: T3TerminalView, context: Context) {
    let coordinator = context.coordinator
    guard focused else {
      coordinator.focused = false
      return
    }
    guard !coordinator.focused, view.window != nil else { return }
    coordinator.focused = true
    if view.window?.firstResponder !== view {
      DispatchQueue.main.async { view.window?.makeFirstResponder(view) }
    }
  }

  /// The emulator's intrinsic width would otherwise widen the whole window.
  func sizeThatFits(_ proposal: ProposedViewSize, nsView: T3TerminalView, context: Context) -> CGSize? {
    CGSize(width: proposal.width ?? 400, height: proposal.height ?? 230)
  }

  static func dismantleNSView(_ view: T3TerminalView, coordinator: Coordinator) {
    coordinator.session.sink = nil
  }

  func makeCoordinator() -> Coordinator { Coordinator(session: session, model: model) }

  final class Coordinator: NSObject, TerminalViewDelegate {
    let session: TerminalSession
    let model: TerminalModel
    /// `focused` as of the last update, to act only on its rising edge.
    var focused = false
    init(session: TerminalSession, model: TerminalModel) {
      self.session = session
      self.model = model
    }

    // SwiftTerm calls these on the main thread; queuing synchronously keeps keystrokes in order.
    func send(source: SwiftTerm.TerminalView, data: ArraySlice<UInt8>) {
      let text = String(decoding: data, as: UTF8.self)
      let session = session
      MainActor.assumeIsolated { session.send(text) }
    }

    func sizeChanged(source: SwiftTerm.TerminalView, newCols: Int, newRows: Int) {
      let session = session
      MainActor.assumeIsolated { session.resize(cols: newCols, rows: newRows) }
    }

    /// ⌘-click on a URL or path (`isTerminalLinkActivation`).
    func requestOpenLink(source: SwiftTerm.TerminalView, link: String, params: [String: String]) {
      let model = model
      Task { @MainActor in model.open(link: link) }
    }

    func setTerminalTitle(source: SwiftTerm.TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: SwiftTerm.TerminalView, directory: String?) {}
    func scrolled(source: SwiftTerm.TerminalView, position: Double) {}
    func clipboardCopy(source: SwiftTerm.TerminalView, content: Data) {
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(String(decoding: content, as: UTF8.self), forType: .string)
    }
    func rangeChanged(source: SwiftTerm.TerminalView, startY: Int, endY: Int) {}
  }
}
