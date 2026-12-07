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
    Visibility.start()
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
    Debug.watchCommandFile()
    DispatchQueue.main.async { MarkdownPreview.openIfRequested() }
  }

  var body: some Scene {
    WindowGroup("T3 Code") {
      RootView(state: state)
        .frame(minWidth: 820, minHeight: 520)
        // The theme's primary color is the app's accent, so selection, links and
        // controls match the send button and the palette in Appearance, not the system's.
        .tint(Theme.primary)
    }
    .defaultSize(width: 1100, height: 780)
    .windowStyle(.hiddenTitleBar)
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
  @State private var addingServer = false
  private let addServerRequests = NotificationCenter.default.publisher(for: .addServer)
  /// `T3_OPEN_SETTINGS=<page>` opens Settings at launch, for scripted checks.
  @State private var settingsPage = Debug.environment["T3_OPEN_SETTINGS"].flatMap(SettingsPage.init(rawValue:))
  /// The environment Settings edits; the window's selection stays put.
  @State private var settingsEnvironment: String?
  @State private var settingsProject: String?
  /// The server and thread open when Settings opened; pairing a server there selects the new one.
  @State private var beforeSettings: (key: String?, tag: String?)?
  /// Tier visibility, kept across launches: 0 shows both lists, 1 the thread list only, 2 neither.
  @AppStorage("sidebar.hiddenTiers") private var hiddenTiers = 0
  @State private var columns = NavigationSplitViewVisibility.all
  @State private var settingsColumns = NavigationSplitViewVisibility.all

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
    let palette = { (intent: PaletteIntent) in
      CommandPalettePresenter.shared.present(intent, state: state)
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
      "commandPalette.toggle": {
        CommandPalettePresenter.shared.toggle(state: state)
        return true
      },
      // With several projects the web asks which one, through the palette.
      "chat.new": { state.sidebar.count > 1 ? palette(.newThreadIn) : newThread() },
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
      "thread.undo": { state.environments.contains { $0.undoLastAction() } },
      "usage.open": { settings(.usage) },
      "theme.select": { palette(.changeTheme) },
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

  /// Snaps unless Settings → Appearance → Panel animations sets a duration,
  /// as the web does; every frame of a slide lays out the whole pane.
  /// The first press hides the projects, the second the thread list, the third brings both back.
  private func toggleSidebar() {
    let ms = ClientSettings.panelAnimationDurationMs
    let animated = ms > 0 && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    withAnimation(animated ? .easeOut(duration: Double(ms) / 1000) : nil) {
      if settingsPage != nil {
        settingsColumns = settingsColumns == .detailOnly ? .all : .detailOnly
      } else {
        hiddenTiers = (hiddenTiers + 1) % 3
        columns = hiddenTiers == 0 ? .all : .detailOnly
      }
    }
  }

  /// Settings keep the two-column layout: its pages in the sidebar, the page beside them.
  /// Otherwise tier 1 is the split view's sidebar and tier 2 leads the detail:
  /// a three-column split view on macOS will not hide its middle column.
  @ViewBuilder private func split(model: AppModel, settingsModel: AppModel) -> some View {
    if settingsPage != nil {
      NavigationSplitView(columnVisibility: $settingsColumns) {
        SettingsSidebar(page: $settingsPage)
          .safeAreaInset(edge: .top, spacing: 0) { SidebarTitleBar(toggle: toggleSidebar) }
          .ignoresSafeArea(.container, edges: .top)
          .toolbar(removing: .sidebarToggle)
      } detail: {
        detail(model: model, settingsModel: settingsModel)
          .environment(\.headerLeadingInset, settingsColumns == .detailOnly ? TitleBar.contentInsetBesideToggle : nil)
          .ignoresSafeArea(.container, edges: .top)
      }
    } else {
      NavigationSplitView(columnVisibility: $columns) {
        SourcesSidebar(state: state, toggle: toggleSidebar, addServer: { addingServer = true })
          .ignoresSafeArea(.container, edges: .top)
          .toolbar(removing: .sidebarToggle)
      } detail: {
        HStack(spacing: 0) {
          if hiddenTiers < 2 {
            ThreadListPane(state: state)
              .environment(\.threadListLeadingInset, hiddenTiers == 1 ? TitleBar.contentInsetBesideToggle : nil)
          }
          detail(model: model, settingsModel: settingsModel)
            .environment(\.headerLeadingInset, hiddenTiers == 2 ? TitleBar.contentInsetBesideToggle : nil)
        }
        .ignoresSafeArea(.container, edges: .top)
      }
      .onAppear { columns = hiddenTiers == 0 ? .all : .detailOnly }
      // Collapsing tier 1 by dragging its edge counts as the first press.
      .onChange(of: columns) { _, columns in
        if columns == .all { hiddenTiers = 0 } else if hiddenTiers == 0 { hiddenTiers = 1 }
      }
    }
  }

  /// Tier 1 holds the toggle; once it is hidden the toggle stays where it was.
  private var sidebarHidden: Bool { settingsPage != nil ? settingsColumns == .detailOnly : hiddenTiers > 0 }

  var body: some View {
    if state.environments.isEmpty {
      VStack(alignment: .leading, spacing: 0) {
        PairingView(state: state)
        T3ConnectView(state: state).padding(.horizontal, 32).frame(maxWidth: 520)
      }
    } else if let model = state.current {
      let settingsModel = settingsEnvironment.flatMap(state.environment) ?? model
      split(model: model, settingsModel: settingsModel)
      .overlay(alignment: .topLeading) {
        if sidebarHidden {
          SidebarToggleButton(open: false, action: toggleSidebar)
            .frame(height: TitleBar.height)
            .padding(.leading, TitleBar.toggleInset)
            .ignoresSafeArea(.container, edges: .top)
        }
      }
      .background(TrafficLights(height: TitleBar.height))
      .environment(\.rpcConnection, model.viewConnection)
      .environment(\.serverCapabilities, model.config["environment"]?["capabilities"] ?? .null)
      .environment(\.environmentConnected, model.phase == .live)
      .shortcutHandlers(handlers(model))
      .onChange(of: state.selectionTag) { state.recordVisit() }
      .onChange(of: settingsPage == nil) { _, closed in
        guard closed else {
          beforeSettings = (state.selectedKey, state.selectionTag)
          return
        }
        guard let before = beforeSettings else { return }
        beforeSettings = nil
        // A thread opened while Settings was up (palette, notification) stays.
        guard state.current?.selectedThreadId == nil, state.current?.draftProjectId == nil else { return }
        if let key = before.key, state.environment(key) != nil { state.selectedKey = key }
        if let tag = before.tag, state.selectionTag != tag { state.select(tag: tag) }
      }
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
              .glassCard(cornerRadius: 8)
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
          environmentId: model.config["environment"]?["environmentId"]?.string ?? "",
          projectTitle: thread.projectId.flatMap { model.project($0)?["title"]?.string } ?? "",
          environmentLabel: model.label,
          editors: model.config["availableEditors"]?.array?.compactMap(\.string) ?? [],
          cwd: thread.worktreePath ?? thread.projectId.flatMap { model.project($0)?["workspaceRoot"]?.string },
          connectionIssue: model.phase == .live || model.lastFailure.isEmpty ? nil : model.lastFailure,
          threadTitle: { id in model.snapshot?["threads"]?.array?.first { $0.id == id }?["title"]?.string },
          threadShell: { id in model.snapshot?["threads"]?.array?.first { $0.id == id } }),
        openThread: { model.open(threadId: $0) },
        sourceControl: { model.sourceControl(projectId: thread.projectId, threadId: thread.threadId, worktreePath: thread.worktreePath) },
        terminal: { model.terminal(projectId: thread.projectId, threadId: thread.threadId, worktreePath: thread.worktreePath) },
        assist: model.composerAssist(projectId: thread.projectId, cwd: thread.worktreePath)
      ).id(model.key + thread.threadId)
    } else if let projectId = model.draftProjectId {
      DraftView(model: model, projectId: projectId, serverLabel: state.environments.count > 1 ? state.label(model) : nil)
    } else {
      ContentUnavailableView(
        "No thread selected", systemImage: "bubble.left.and.text.bubble.right",
        description: Text("Pick a thread, or press ⌘N to start one."))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .workspaceHeader {}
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

private struct ServerCapabilitiesKey: EnvironmentKey {
  static let defaultValue: JSON = .null
}

extension EnvironmentValues {
  var rpcConnection: RpcConnection? {
    get { self[RpcConnectionKey.self] }
    set { self[RpcConnectionKey.self] = newValue }
  }

  /// `server.getConfig` → `environment.capabilities` of the shown environment.
  var serverCapabilities: JSON {
    get { self[ServerCapabilitiesKey.self] }
    set { self[ServerCapabilitiesKey.self] = newValue }
  }
}

