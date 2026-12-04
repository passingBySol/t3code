import AppKit
import SwiftUI
import T3Core
import T3Net
import UniformTypeIdentifiers



@main
struct T3App: App {
  @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate
  @State private var state: AppState

  init() {
    // Writing to a socket or pipe whose peer closed (the server child, ssh, a
    // CLI client, a forwarded port) raises SIGPIPE, which kills the app
    // silently. Ignored, the write fails with EPIPE and the caller handles it.
    signal(SIGPIPE, SIG_IGN)
    let state = AppState()
    _state = State(initialValue: state)
    DesktopShell.shared.attach(state)
    Shortcuts.shared.install(state)
    // A SwiftPM executable starts as a background process without a Dock icon.
    NSApplication.shared.setActivationPolicy(.regular)
    NSApplication.shared.activate()
    AppearanceSettingsView.apply(UserDefaults.standard.string(forKey: "appearance") ?? "system")
    Debug.scheduleSnapshot()
    Debug.traceOcclusion()
    Debug.scheduleHide()
    Debug.scheduleZoom()
    SmoothWheelScroller.shared.install()
    Debug.scheduleWheel()
    Debug.scheduleViewCensus()
    Debug.applyWindowSize()
    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { FrameMeter.shared.start() }
    Debug.scheduleInput()
  }

  var body: some Scene {
    WindowGroup("T3 Code") {
      RootView(state: state)
        .frame(minWidth: 820, minHeight: 520)
    }
    .defaultSize(width: 1100, height: 780)
    .commands {
      CommandGroup(replacing: .appSettings) {
        Button("Settings…") { NotificationCenter.default.post(name: .showSettings, object: nil) }
          .keyboardShortcut(",", modifiers: .command)
        T3ConnectMenuItem()
      }
      // Each item shows the user's binding and runs the handler a key press would (`Shortcuts`).
      CommandGroup(replacing: .newItem) {
        item("New Thread", "chat.new")
        item("New Thread in Current Project", "chat.newLocal")
        Button("Add Server…") { NotificationCenter.default.post(name: .addServer, object: nil) }
      }
      CommandGroup(replacing: .sidebar) {
        item("Toggle Sidebar", "sidebar.toggle")
        item("Toggle Thread Details", "threadPanel.toggle")
        item("Toggle Terminal", "terminal.toggle")
        item("Toggle Browser", "preview.toggle")
        item("Show Changes", "diff.toggle")
        Divider()
        item("Back", "navigation.back")
        item("Forward", "navigation.forward")
        item("Command Palette…", "commandPalette.toggle")
        item("Find in Thread", "chat.find")
        item("Usage", "usage.open")
        item("Cycle Appearance", "appearance.cycle")
        item("Themes…", "theme.select")
        Divider()
      }
      CommandGroup(before: .toolbar) {
        Button("Actual Size") { Zoom.shared.reset() }.keyboardShortcut("0", modifiers: .command)
        Button("Zoom In") { Zoom.shared.zoomIn() }.keyboardShortcut("=", modifiers: .command)
        Button("Zoom Out") { Zoom.shared.zoomOut() }.keyboardShortcut("-", modifiers: .command)
        Divider()
      }
      CommandMenu("Thread") {
        item("Previous Thread", "thread.previous")
        item("Next Thread", "thread.next")
        Divider()
        item("Stop", "thread.stop").disabled(state.current?.thread?.running != true)
        item("Settle or Unsettle", "thread.settle")
        item("Pin or Unpin", "thread.pin")
        item("Copy Reference", "thread.copyReference")
        item("Open in Editor", "editor.openFavorite")
        Divider()
        ForEach(1...9, id: \.self) { index in
          item("Jump to Thread \(index)", "thread.jump.\(index)")
        }
      }
    }
    T3ConnectWindow(state: state)
  }

  private func item(_ title: String, _ command: String) -> some View {
    Button(title) { Shortcuts.shared.menu(command) }.menuShortcut(command)
  }
}

struct RootView: View {
  let state: AppState
  @State private var showingPalette = false
  @State private var addingServer = false
  private let addServerRequests = NotificationCenter.default.publisher(for: .addServer)
  /// `T3_OPEN_SETTINGS=<page>` opens Settings at launch, for scripted checks.
  @State private var settingsPage = Debug.environment["T3_OPEN_SETTINGS"].flatMap(SettingsPage.init(rawValue:))
  /// The environment Settings edits; the window's selection stays put.
  @State private var settingsEnvironment: String?
  @State private var settingsProject: String?
  @State private var paletteQuery = ""
  @State private var columns = NavigationSplitViewVisibility.all

  /// Window-wide commands (AppSidebarLayout.tsx, _chat.tsx, Sidebar.tsx, CommandPalette.tsx).
  private func handlers(_ model: AppModel) -> [String: () -> Bool] {
    let row = { (shelf: (ProjectSection) -> [ThreadRow]) in
      let selected = state.selectionTag
      return state.sidebar.contains { shelf($0).contains { $0.id == selected } }
    }
    let newThread = {
      guard let project = model.thread?.projectId ?? model.draftProjectId ?? model.sections.first?.id else { return false }
      model.startDraft(projectId: project)
      return true
    }
    let palette = { (query: String) in
      paletteQuery = query
      showingPalette = true
      return true
    }
    let settings = { (page: SettingsPage) in
      NotificationCenter.default.post(name: .showSettings, object: page)
      return true
    }
    let thread = { (action: ThreadAction) -> Bool in
      guard let id = model.selectedThreadId else { return false }
      Task { await model.perform(action, threadId: id) }
      return true
    }
    var handlers: [String: () -> Bool] = [
      "sidebar.toggle": {
        toggleSidebar()
        return true
      },
      "navigation.back": { state.navigate(-1) },
      "navigation.forward": { state.navigate(1) },
      "commandPalette.toggle": { palette("") },
      // With several projects the web asks which one, through the palette.
      "chat.new": { model.sections.count > 1 ? palette("New thread in ") : newThread() },
      "chat.newLocal": newThread,
      "thread.previous": {
        state.openRelative(-1)
        return true
      },
      "thread.next": {
        state.openRelative(1)
        return true
      },
      "thread.stop": {
        guard let thread = model.thread, thread.running else { return false }
        Task { await thread.interrupt() }
        return true
      },
      "thread.settle": { thread(row(\.settled) ? .unsettle : .settle) },
      "thread.pin": { thread(row(\.pinned) ? .unpin : .pin) },
      "thread.undo": model.undoLastAction,
      "usage.open": { settings(.usage) },
      "theme.select": { settings(.appearance) },
      "appearance.cycle": {
        let modes = ["system", "light", "dark"]
        let current = UserDefaults.standard.string(forKey: "appearance") ?? "system"
        let next = modes[((modes.firstIndex(of: current) ?? 0) + 1) % modes.count]
        UserDefaults.standard.set(next, forKey: "appearance")
        AppearanceSettingsView.apply(next)
        return true
      },
    ]
    for index in 1...9 {
      handlers["thread.jump.\(index)"] = {
        guard let row = state.orderedThreads[safe: index - 1] else { return false }
        state.open(row)
        return true
      }
    }
    return handlers
  }

  /// A bare assignment snaps; the web slides the sidebar.
  private func toggleSidebar() {
    withAnimation { columns = columns == .detailOnly ? .all : .detailOnly }
  }

  var body: some View {
    if state.environments.isEmpty {
      VStack(alignment: .leading, spacing: 0) {
        PairingView(state: state)
        T3ConnectView(state: state).padding(.horizontal, 32).frame(maxWidth: 520)
      }
    } else if let model = state.current {
      let settingsModel = settingsEnvironment.flatMap(state.environment) ?? model
      NavigationSplitView(columnVisibility: $columns) {
        Group {
          if settingsPage != nil {
            SettingsSidebar(page: $settingsPage)
          } else {
            ServersSidebar(state: state, addServer: { addingServer = true })
          }
        }
        .safeAreaInset(edge: .top, spacing: 0) { SidebarTitleBar(toggle: toggleSidebar) }
        .toolbar(removing: .sidebarToggle)
      } detail: {
        detail(model: model, settingsModel: settingsModel)
          .toolbar {
            // The web keeps the toggle where it was once the sidebar is hidden.
            if columns == .detailOnly {
              ToolbarItem(placement: .navigation) { SidebarToggleButton(open: false, action: toggleSidebar) }
                .sharedBackgroundHidden()
            }
          }
      }
      .environment(\.rpcConnection, model.viewConnection)
      .sheet(isPresented: $showingPalette) {
        CommandPaletteView(model: model, query: paletteQuery) { showingPalette = false }
      }
      .shortcutHandlers(handlers(model))
      .onChange(of: state.selectionTag) { state.recordVisit() }
      .modifier(ScriptedPullRequest(model: model))
      .onReceive(NotificationCenter.default.publisher(for: .showSettings)) { note in
        settingsPage = note.object as? SettingsPage ?? settingsPage ?? .general
      }
      .sheet(isPresented: $addingServer) {
        PairingView(state: state) { addingServer = false }
      }
      .onReceive(addServerRequests) { _ in addingServer = true }
      .background {
        // ⌘+ (⇧⌘=) also zooms in, as in the Electron menu's hidden accelerator.
        Button("") { Zoom.shared.zoomIn() }.keyboardShortcut("+", modifiers: .command).hidden()
      }
      // Text without an explicit font follows the zoom too.
      .font(Theme.Text.sm)
      .overlay(alignment: .bottom) {
        if let error = model.actionError {
          Button { model.actionError = nil } label: {
            Text(error).font(.caption).foregroundStyle(.red).padding(8)
              .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
          }
          .buttonStyle(.plain)
          .accessibilityHint("Dismisses the error")
          .padding()
        }
      }
    }
  }

  @ViewBuilder private func detail(model: AppModel, settingsModel: AppModel) -> some View {
    if let page = settingsPage {
      SettingsDetail(
        state: state, page: page, model: settingsModel, environmentKey: $settingsEnvironment,
        projectKey: $settingsProject, close: { settingsPage = nil })
    } else if let thread = model.thread {
      ThreadView(
        model: thread, providers: model.providers,
        context: ThreadContext(
          projectTitle: thread.projectId.flatMap { model.project($0)?["title"]?.string } ?? "",
          environmentLabel: model.label,
          editors: model.config["availableEditors"]?.array?.compactMap(\.string) ?? [],
          cwd: thread.worktreePath ?? thread.projectId.flatMap { model.project($0)?["workspaceRoot"]?.string }),
        openThread: { model.open(threadId: $0) },
        sourceControl: { model.sourceControl(projectId: thread.projectId, threadId: thread.threadId, worktreePath: thread.worktreePath) },
        terminal: { model.terminal(projectId: thread.projectId, threadId: thread.threadId, worktreePath: thread.worktreePath) },
        assist: model.composerAssist(projectId: thread.projectId, cwd: thread.worktreePath)
      ).id(model.key + thread.threadId)
    } else if let projectId = model.draftProjectId {
      DraftView(model: model, projectId: projectId)
    } else {
      ContentUnavailableView(
        "No thread selected", systemImage: "bubble.left.and.text.bubble.right",
        description: Text("Pick a thread, or press ⌘N to start one."))
    }
  }
}

struct ServerSettingsView: View {
  let model: AppModel
  let state: AppState
  @State private var confirmingForget = false

  var body: some View {
    SettingsSection("Server") {
      SettingsRow("Name") { value(model.config["environment"]?["label"]?.string) }
      SettingsRow("Version") { value(model.config["environment"]?["serverVersion"]?.string) }
      SettingsRow("Working directory") { value(model.config["cwd"]?.string) }
      SettingsRow("Connection") {
        switch model.phase {
        case .live: Text("Connected").font(Theme.Text.sm).foregroundStyle(Theme.success)
        case .connecting: value("Connecting…")
        case .needsPairing: value("Not paired")
        case .failed(let message): Text(message).font(Theme.Text.sm).foregroundStyle(Theme.error)
        }
      }
      SettingsRow("Forget this server", description: "The saved credential is removed. You will need a new pairing link to reconnect.") {
        Button("Forget…", role: .destructive) { confirmingForget = true }.controlSize(.small)
      }
    }
    .confirmationDialog("Forget this server?", isPresented: $confirmingForget) {
      Button("Forget", role: .destructive) { state.remove(model) }
    } message: {
      Text("The saved credential is removed. You will need a new pairing link to reconnect.")
    }
  }

  private func value(_ text: String?) -> some View {
    Text(text ?? "—").font(Theme.Text.sm).foregroundStyle(Theme.mutedForeground).textSelection(.enabled).lineLimit(1)
      .truncationMode(.middle)
  }
}

/// ⌘K: jump to a thread by title or content, or run an action.
struct CommandPaletteView: View {
  let model: AppModel
  @State var query: String
  let close: () -> Void
  @State private var serverMatches: [AppModel.SearchMatch] = []

  private var titleMatches: [(id: String, title: String, project: String)] {
    let needle = query.trimmingCharacters(in: .whitespaces).lowercased()
    let all = model.threadTitles
    guard !needle.isEmpty else { return Array(all.prefix(8)) }
    return Array(all.filter { $0.title.localizedStandardContains(needle) }.prefix(12))
  }

  private var actions: [(title: String, run: () -> Void)] {
    var list: [(String, () -> Void)] = model.sections.map { section in
      ("New thread in \(section.title)", { model.startDraft(projectId: section.id) })
    }
    list.append(("Archived threads…", { NotificationCenter.default.post(name: .showArchived, object: nil) }))
    list.append(("Add server or SSH host…", { NotificationCenter.default.post(name: .addServer, object: nil) }))
    list.append(("Pull requests…", { NotificationCenter.default.post(name: .showPullRequests, object: nil) }))
    list.append(("Settings…", { NotificationCenter.default.post(name: .showSettings, object: nil) }))
    let needle = query.trimmingCharacters(in: .whitespaces).lowercased()
    return needle.isEmpty ? list : list.filter { $0.0.localizedStandardContains(needle) }
  }

  var body: some View {
    VStack(spacing: 0) {
      TextField("Search threads or run a command", text: $query)
        .textFieldStyle(.plain)
        .font(.title3)
        .padding(14)
        .onSubmit(openFirst)
      Divider()
      List {
        if !titleMatches.isEmpty {
          Section("Threads") {
            ForEach(titleMatches, id: \.id) { match in
              Button { open(match.id) } label: {
                HStack {
                  Text(match.title).lineLimit(1)
                  Spacer()
                  Text(match.project).foregroundStyle(.secondary).font(.caption)
                }
              }
              .buttonStyle(.plain)
            }
          }
        }
        if !serverMatches.isEmpty {
          Section("In messages") {
            ForEach(serverMatches) { match in
              Button { open(match.threadId) } label: {
                VStack(alignment: .leading, spacing: 2) {
                  Text(match.title).lineLimit(1)
                  Text(match.snippet).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
              }
              .buttonStyle(.plain)
            }
          }
        }
        if !actions.isEmpty {
          Section("Actions") {
            ForEach(Array(actions.enumerated()), id: \.offset) { _, action in
              Button(action.title) {
                close()
                action.run()
              }
              .buttonStyle(.plain)
            }
          }
        }
      }
    }
    .frame(width: 560, height: 420)
    .task(id: query) {
      // Wait for a pause in typing before asking the server.
      try? await Task.sleep(for: .milliseconds(220))
      if Task.isCancelled { return }
      serverMatches = await model.searchThreads(query)
    }
    .onExitCommand(perform: close)
    .shortcutHandlers([
      "commandPalette.toggle": {
        close()
        return true
      }
    ])
  }

  private func open(_ id: String) {
    close()
    model.open(threadId: id)
  }

  private func openFirst() {
    if let first = titleMatches.first {
      open(first.id)
    } else if let first = serverMatches.first {
      open(first.threadId)
    }
  }
}

extension Notification.Name {
  static let showArchived = Notification.Name("T3ShowArchived")
  static let showPullRequests = Notification.Name("T3ShowPullRequests")
  static let addProject = Notification.Name("T3AddProject")
  static let addServer = Notification.Name("T3AddServer")
}

extension Array {
  subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}

private struct RpcConnectionKey: EnvironmentKey {
  static let defaultValue: RpcConnection? = nil
}

extension EnvironmentValues {
  var rpcConnection: RpcConnection? {
    get { self[RpcConnectionKey.self] }
    set { self[RpcConnectionKey.self] = newValue }
  }
}

