import AppKit
import SwiftUI
import T3Core
import T3Net
import UniformTypeIdentifiers

/// Every environment's projects in one list, laid out like the web sidebar:
/// search on top, tinted project groups, utility icons in the footer.
struct ServersSidebar: View {
  let state: AppState
  let addServer: () -> Void
  @State private var query = ""
  @State private var step = SidebarStep()

  var body: some View {
    VStack(spacing: 0) {
      SidebarSearchHeader(state: state, query: $query) { step = SidebarStep(count: step.count + 1, delta: $0) }
        // SidebarGroup's `p-2` under the 52px title bar row.
        .padding(Zoom.px(8))
      SidebarView(state: state, query: query.trimmingCharacters(in: .whitespacesAndNewlines), step: step)
    }
    .background(Theme.sidebar.ignoresSafeArea())
    .navigationSplitViewColumnWidth(min: Zoom.px(220), ideal: Zoom.px(280))
    .onChange(of: Zoom.shared.factor) { old, new in SidebarColumn.rescale(by: new / old) }
    .safeAreaInset(edge: .bottom, spacing: 0) {
      VStack(spacing: 0) {
        if let model = state.environments.first(where: { $0.undoNotice != nil }) {
          UndoNotice(model: model).padding(.horizontal, Zoom.px(8))
        }
        if let model = state.current { SidebarFooter(model: model, addServer: addServer) }
      }
      .background(Theme.sidebar)
    }
  }
}

/// One ↑/↓ press from the search field; `count` makes repeated presses distinct.
struct SidebarStep: Equatable {
  var count = 0
  var delta = 0
}

struct PairingView: View {
  let state: AppState
  var done: (() -> Void)?
  @State private var link = ""

  var body: some View {
    VStack(alignment: .leading, spacing: Zoom.px(12)) {
      if done == nil, case .failed = state.localBackend.phase {
        LocalServerSettingsView(backend: state.localBackend).padding(.bottom, 20)
      } else if done == nil, state.localBackend.phase != .off {
        LocalBackendStatus(backend: state.localBackend).padding(.bottom, 20)
      }
      Text("Connect to a T3 Code server").font(.ui(.title2).bold())
      Text("Paste a pairing link from `t3 pair` or Settings → Connections.")
        .foregroundStyle(.secondary)
      TextField("http://host:port/pair#token=…", text: $link)
        .textFieldStyle(.roundedBorder)
        .onSubmit(connect)
      HStack {
        Button("Connect", action: connect).keyboardShortcut(.defaultAction)
        if let done { Button("Cancel", action: done) }
        if state.pairing { ProgressView().controlSize(.small) }
      }
      if let message = state.pairingError {
        Text(message).foregroundStyle(.red).textSelection(.enabled)
      }
      SshConnectSection(state: state, done: done)
    }
    .padding(Zoom.px(32))
    .frame(maxWidth: Zoom.px(520))
  }

  private func connect() {
    Task {
      await state.pair(link)
      if state.pairingError == nil { done?() }
    }
  }
}

/// SidebarThreadHeader.tsx: the thread title filter plus add-project and new-thread.
struct SidebarSearchHeader: View {
  let state: AppState
  @Binding var query: String
  /// ↑/↓ in the field walk the matching threads, as the web's search results do.
  var arrow: (Int) -> Void = { _ in }
  @State private var hovered = false

  var body: some View {
    HStack(spacing: Zoom.px(4)) {
      HStack(spacing: Zoom.px(8)) {
        Image(systemName: "magnifyingglass")
          .font(.scaled(14))
          .foregroundStyle(Theme.mutedForeground.opacity(0.6))
          .accessibilityHidden(true)
        // A plain field ignores a styled prompt on macOS, so the muted placeholder is an overlay.
        TextField("", text: $query)
          .textFieldStyle(.plain)
          .accessibilityLabel("Search threads")
          .font(.scaled(13, weight: .medium))
          .onKeyPress(.downArrow) {
            arrow(1)
            return .handled
          }
          .onKeyPress(.upArrow) {
            arrow(-1)
            return .handled
          }
          .onKeyPress(.escape) {
            guard !query.isEmpty else { return .ignored }
            query = ""
            return .handled
          }
          // Enter keeps the thread the arrows opened and clears the search.
          .onSubmit { query = "" }
          .overlay(alignment: .leading) {
            if query.isEmpty {
              Text("Search").font(.scaled(13, weight: .medium)).foregroundStyle(Theme.mutedForeground)
                .allowsHitTesting(false)
            }
          }
        if !query.isEmpty {
          Button { query = "" } label: {
            Image(systemName: "xmark.circle.fill").font(.scaled(12))
          }
          .buttonStyle(.plain)
          .foregroundStyle(Theme.mutedForeground)
          .help("Clear search")
          .accessibilityLabel("Clear search")
        }
      }
      .padding(.horizontal, Zoom.px(8))
      .frame(height: Zoom.px(32))
      .background(hovered ? Theme.sidebarRowHover : .clear, in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
      .onHover { hovered = $0 }
      SidebarIconButton(icon: "folder.badge.plus", label: "Add project", size: 28) {
        NotificationCenter.default.post(name: .addProject, object: nil)
      }
      SidebarIconButton(icon: "square.and.pencil", label: "New thread", size: 28) {
        guard let model = state.current else { return }
        if let project = model.thread?.projectId ?? model.sections.first?.id { model.startDraft(projectId: project) }
      }
    }
  }
}

/// `SidebarMenuButton size="icon"`: a muted glyph on a hover surface.
struct SidebarIconButton: View {
  let icon: String
  let label: String
  var size: CGFloat = 32
  var glyph: LucideGlyph.Kind?
  let action: () -> Void
  @State private var hovered = false

  var body: some View {
    Button(action: action) {
      Group {
        if let glyph { LucideGlyph(kind: glyph).icon(size: Zoom.px(16)) } else { Image(systemName: icon).font(.scaled(14)) }
      }
        .foregroundStyle(hovered ? Theme.foreground : Theme.mutedForeground.opacity(0.75))
        .frame(width: Zoom.px(size), height: Zoom.px(size))
        .background(hovered ? Theme.sidebarRowHover : .clear, in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hovered = $0 }
    .help(label)
    .accessibilityLabel(label)
  }
}

enum Shelf { case pinned, active, snoozed, settled }

/// Every environment's projects, grouped across environments; each action goes
/// to the environment that owns the row or project.
struct SidebarView: View {
  let state: AppState
  /// Trimmed title filter; empty shows every thread.
  let query: String
  var step = SidebarStep()
  /// "<shelf>|<section>" for shelves toggled away from their default (snoozed
  /// and settled collapsed, working open).
  @State private var shelfToggles: Set<String> = []
  @AppStorage("sidebar.collapsedProjects") private var collapsedProjects = ""
  @AppStorage("sidebar.projectColors") private var projectColors = ""
  @State private var dropTarget: String?
  @State private var renaming: ThreadRow?
  @State private var renameText = ""
  @State private var deleting: ThreadRow?
  @State private var confirming: ThreadActionConfirmation?
  @State private var showingArchived = false
  @State private var showingPullRequests = false
  @State private var addingProject = false
  @State private var projectPath = ""
  @State private var renamingProject: ProjectSection?
  @State private var projectTitle = ""
  @State private var removingProject: ProjectSection?
  @State private var customSnoozing: ThreadRow?
  /// The section whose color popover is open (from the hover button or the menu).
  @State private var colorPicking: String?
  @State private var removingServer: AppModel?
  /// Add project with several servers: which one it goes to.
  @State private var choosingProjectServer = false
  @State private var projectTarget: AppModel?
  /// A selected thread to reveal once its row exists (a new thread arrives after its selection).
  @State private var pendingReveal: String?
  /// Clicking a row focuses the list, so ↑/↓ then move between threads like a native list.
  @FocusState private var focused: Bool
  @State private var hoverCard = ThreadHoverCard()

  var body: some View {
    let colors = ProjectTint.decode(projectColors)
    let collapsed = Set(collapsedProjects.split(separator: "\n").map(String.init))
    let shown = state.sidebar.compactMap(filtered)
    ScrollViewReader { proxy in
      ScrollView {
        // One shared minute tick for every relative time; rows only repaint when their label changes.
        TimelineView(.everyMinute) { context in
          LazyVStack(alignment: .leading, spacing: Zoom.px(6)) {
            if state.environments.count > 1 { servers }
            ForEach(shown) { section in
              group(section, now: context.date, color: colors[section.id], expanded: !collapsed.contains(section.id))
            }
            if !query.isEmpty, shown.isEmpty {
              Text("No threads found").font(Theme.Text.xs).foregroundStyle(Theme.mutedForeground)
                .padding(.horizontal, Zoom.px(10)).frame(height: Zoom.px(32))
            }
          }
          .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { hoverCard.rowWidth = $0 }
          .padding(.horizontal, Zoom.px(8))
          .padding(.bottom, Zoom.px(8))
        }
      }
      .focusable()
      .focused($focused)
      .focusEffectDisabled()
      .onKeyPress(.downArrow) {
        move(1, proxy: proxy)
        return .handled
      }
      .onKeyPress(.upArrow) {
        move(-1, proxy: proxy)
        return .handled
      }
      .onChange(of: step) { move(step.delta, proxy: proxy) }
      .onChange(of: state.selectionTag) { _, tag in
        pendingReveal = tag
        reveal(proxy: proxy)
      }
      .onChange(of: state.sidebar) { reveal(proxy: proxy) }
    }
    .alert("Add project on \(projectTarget.map(state.label) ?? "the server")", isPresented: $addingProject) {
      TextField("Folder path on the server", text: $projectPath)
      Button("Add") { Task { await projectTarget?.addProject(path: projectPath, title: nil) } }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("The server is on another machine, so enter the folder's path there.")
    }
    .confirmationDialog("Add a project on which server?", isPresented: $choosingProjectServer) {
      ForEach(state.environments, id: \.key) { environment in
        Button(state.label(environment)) { addProject(environment) }
      }
    }
    .confirmationDialog(
      "Remove \(removingServer.map(state.label) ?? "server") from this device?",
      isPresented: Binding(get: { removingServer != nil }, set: { if !$0 { removingServer = nil } })
    ) {
      if let server = removingServer {
        Button("Remove", role: .destructive) {
          // Removing swaps the detail view's toolbar; doing that while the
          // dialog's sheet is still dismissing raised an AppKit exception.
          Task {
            try? await Task.sleep(for: .milliseconds(300))
            state.remove(server)
          }
        }
      }
    } message: {
      Text("This forgets its pairing, credentials, and cached threads here.")
    }
    .sheet(item: $customSnoozing) { thread in
      CustomSnoozeSheet(
        title: thread.title,
        snooze: { until in
          customSnoozing = nil
          run(.snooze(until: until), thread)
        },
        cancel: { customSnoozing = nil })
    }
    .alert("Rename project", isPresented: Binding(get: { renamingProject != nil }, set: { if !$0 { renamingProject = nil } })) {
      TextField("Title", text: $projectTitle)
      Button("Rename") {
        if let project = renamingProject {
          Task {
            await state.environment(project.representative.environment)?
              .renameProject(project.representative.projectId, title: projectTitle)
          }
        }
        renamingProject = nil
      }
      Button("Cancel", role: .cancel) { renamingProject = nil }
    }
    .confirmationDialog(
      "Remove “\(removingProject?.title ?? "")”?",
      isPresented: Binding(get: { removingProject != nil }, set: { if !$0 { removingProject = nil } })
    ) {
      Button("Remove", role: .destructive) {
        if let project = removingProject {
          Task {
            await state.environment(project.representative.environment)?.removeProject(project.representative.projectId)
          }
        }
        removingProject = nil
      }
    } message: {
      Text("The project leaves T3 Code. Its folder and files are not touched.")
    }
    .onDisappear { hoverCard.tearDown() }
    .onReceive(NotificationCenter.default.publisher(for: .showArchived)) { _ in showingArchived = true }
    .onReceive(NotificationCenter.default.publisher(for: .showPullRequests)) { _ in showingPullRequests = true }
    // With several servers the web asks which one first.
    .onReceive(NotificationCenter.default.publisher(for: .addProject)) { note in
      if let model = (note.object as? String).flatMap(state.environment) {
        addProject(model)
      } else if state.environments.count > 1 {
        choosingProjectServer = true
      } else if let model = state.current {
        addProject(model)
      }
    }
    .sheet(isPresented: $showingPullRequests) {
      if let model = state.current { PullRequestsView(model: model) { showingPullRequests = false } }
    }
    .sheet(isPresented: $showingArchived) {
      if let model = state.current { ArchivedThreadsView(model: model) { showingArchived = false } }
    }
    .alert("Rename thread", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
      TextField("Title", text: $renameText)
      Button("Rename") {
        let title = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        if let thread = renaming, !title.isEmpty {
          Task { await state.environment(thread.environment)?.perform(.rename(title), threadId: thread.threadId) }
        }
        renaming = nil
      }
      Button("Cancel", role: .cancel) { renaming = nil }
    }
    .confirmationDialog(
      "Delete “\(deleting?.title ?? "")”?",
      isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })
    ) {
      Button("Delete", role: .destructive) {
        if let thread = deleting {
          Task { await state.environment(thread.environment)?.perform(.delete, threadId: thread.threadId) }
        }
        deleting = nil
      }
    } message: {
      Text("The thread and its history are removed. This cannot be undone.")
    }
    .confirmationDialog(
      "\(confirming?.verb ?? "") “\(confirming?.title ?? "")”?",
      isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } })
    ) {
      Button(confirming?.verb ?? "Continue") {
        if let ask = confirming {
          Task { await state.environment(ask.environment)?.perform(ask.action, threadId: ask.threadId) }
        }
        confirming = nil
      }
    }
  }

  private var servers: some View {
    VStack(alignment: .leading, spacing: 1) {
      Text("Servers").font(.scaled(12, weight: .medium)).foregroundStyle(Theme.mutedForeground.opacity(0.6))
        .padding(.horizontal, Zoom.px(8)).frame(height: Zoom.px(28))
      ForEach(state.environments, id: \.key) { environment in
        let tunnel = SshEnvironments.shared.status(for: environment.server.httpBase)
        Button { state.selectedKey = environment.key } label: {
          HStack(spacing: Zoom.px(6)) {
            Image(systemName: "server.rack").foregroundStyle(Theme.mutedForeground).accessibilityHidden(true)
            // Two servers often share a machine name; the address tells them apart.
            VStack(alignment: .leading, spacing: 0) {
              Text(environment.label).lineLimit(1)
                .fontWeight(environment.key == state.current?.key ? .semibold : .regular)
              Text(state.address(environment)).font(Theme.Text.xxs).foregroundStyle(Theme.mutedForeground)
                .lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 0)
            if let tunnel {
              Image(systemName: "exclamationmark.triangle").foregroundStyle(Theme.warning).accessibilityLabel(tunnel)
            }
            switch environment.phase {
            case .live: Circle().fill(Theme.success).frame(width: Zoom.px(6), height: Zoom.px(6)).accessibilityLabel("Connected")
            case .failed: Circle().fill(Theme.error).frame(width: Zoom.px(6), height: Zoom.px(6)).accessibilityLabel("Failed")
            default: ProgressView().controlSize(.mini).accessibilityLabel("Connecting")
            }
          }
          .font(Theme.Text.xs)
          .padding(.horizontal, Zoom.px(10))
          .frame(minHeight: Zoom.px(36))
          .contentShape(Rectangle())
          .accessibilityElement(children: .combine)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(environment.key == state.current?.key ? .isSelected : [])
        .help(tunnel ?? "New projects and the footer act on the selected server")
        .contextMenu {
          Button("Remove Server…", role: .destructive) { removingServer = environment }
        }
      }
    }
  }

  private func group(_ section: ProjectSection, now: Date, color: UInt32?, expanded: Bool) -> some View {
    let owner = state.environment(section.representative.environment)
    let open = expanded || !query.isEmpty
    let reorders = query.isEmpty
    let settledOpen = !query.isEmpty || shelfToggles.contains("settled|\(section.id)")
    let snoozedOpen = !query.isEmpty || shelfToggles.contains("snoozed|\(section.id)")
    let workingOpen = !shelfToggles.contains("working|\(section.id)")
    return VStack(alignment: .leading, spacing: 1) {
      ProjectHeader(
        section: section, expanded: open, color: color,
        picking: Binding(
          get: { colorPicking == section.id },
          set: { colorPicking = $0 ? section.id : colorPicking == section.id ? nil : colorPicking }),
        toggle: { toggleProject(section.id) },
        newThread: { owner?.startDraft(projectId: section.representative.projectId) },
        setColor: { setColor($0, for: section.id) }
      )
      .contextMenu {
        Button("New Thread") { owner?.startDraft(projectId: section.representative.projectId) }
        Button("Set Color…") { colorPicking = section.id }
        Divider()
        Button("Rename Project…") {
          projectTitle = section.title
          renamingProject = section
        }
        Button("Remove Project…", role: .destructive) { removingProject = section }
      }
      if open {
        ForEach(section.pinned) { row($0, .pinned, now: now, section: section, siblings: reorders ? section.pinned : nil) }
        if !section.working.isEmpty {
          ShelfDivider(label: "Working", count: section.working.count, expanded: workingOpen) {
            toggleShelf("working|\(section.id)")
          }
          if workingOpen {
            ForEach(section.working) { row($0, .active, now: now, section: section, siblings: nil) }
          }
        }
        let activeSiblings = reorders && owner?.canReorderActive == true ? section.active : nil
        ForEach(section.active) { row($0, .active, now: now, section: section, siblings: activeSiblings) }
        if section.pinned.isEmpty, section.active.isEmpty, section.working.isEmpty, query.isEmpty {
          Text("No active threads").font(Theme.Text.xs).foregroundStyle(Theme.mutedForeground.opacity(0.7))
            .padding(.horizontal, Zoom.px(10)).frame(height: Zoom.px(28))
        }
        if !section.snoozed.isEmpty {
          ShelfDivider(label: "Snoozed", count: section.snoozed.count, expanded: snoozedOpen, tint: Theme.info) {
            toggleShelf("snoozed|\(section.id)")
          }
          ForEach(shown(section.snoozed, open: snoozedOpen)) { row($0, .snoozed, now: now, section: section, siblings: nil) }
        }
        if !section.settled.isEmpty {
          ShelfDivider(label: "Settled", count: section.settled.count, expanded: settledOpen) {
            toggleShelf("settled|\(section.id)")
          }
          ForEach(shown(section.settled, open: settledOpen)) { row($0, .settled, now: now, section: section, siblings: nil) }
        }
      }
    }
    .padding(.bottom, open ? 4 : 0)
    .background {
      if let color {
        // The web's container tint plus an inset 2px edge, so the color still reads at low opacity.
        Color(hex: color).opacity(ProjectTint.opacity)
          .overlay(alignment: .leading) {
            Color(hex: color).opacity(min(1, ProjectTint.opacity * 2 + 0.35)).frame(width: 2)
          }
          .clipShape(RoundedRectangle(cornerRadius: Theme.radius))
      }
    }
  }

  private func row(_ thread: ThreadRow, _ shelf: Shelf, now: Date, section: ProjectSection, siblings: [ThreadRow]?)
    -> some View
  {
    SidebarThreadRow(
      thread: thread, time: RowTime.label(shelf == .settled ? thread.settledAt : thread.activityAt, now: now),
      shelf: shelf, active: thread.id == state.selectionTag,
      select: {
        state.select(tag: thread.id)
        focused = true
      },
      perform: { run($0, thread) },
      customSnooze: { customSnoozing = thread }
    )
    .accessibilityAddTraits(thread.id == state.selectionTag ? .isSelected : [])
    .onContinuousHover { phase in
      switch phase {
      case .active(let location):
        hoverCard.hover(thread.id, at: location) {
          state.environment(thread.environment).map {
            ThreadHoverCardInfo(thread, model: $0, environmentLabel: state.label($0))
          }
        }
      case .ended: hoverCard.leave(thread.id)
      }
    }
    // A row that moves shelves or scrolls out of the lazy stack never reports `.ended`.
    .onDisappear { hoverCard.leave(thread.id) }
    .id(thread.id)
    .overlay(alignment: .top) {
      if dropTarget == thread.id { Rectangle().fill(Theme.primary).frame(height: 2) }
    }
    .draggable(thread.id)
    .dropDestination(for: String.self) { items, _ in
      guard let siblings, let dragged = items.first else { return false }
      return drop(dragged, onto: thread, in: siblings, section: section, pinned: shelf == .pinned)
    } isTargeted: { targeted in
      if targeted, siblings != nil { dropTarget = thread.id } else if dropTarget == thread.id { dropTarget = nil }
    }
    .contextMenu {
      // threadActionMenu.logic.ts, trimmed to the actions this app keeps.
      let forkTargets = state.environment(thread.environment)?.forkTargets(thread) ?? []
      if !forkTargets.isEmpty {
        Menu("Fork To") {
          ForEach(forkTargets, id: \.label) { target in
            Button(target.label) {
              Task { await state.environment(thread.environment)?.fork(threadId: thread.threadId, to: target.selection) }
            }
          }
        }
      }
      if shelf == .pinned {
        action("Unpin Thread", .unpin, thread)
      } else {
        action("Pin Thread", .pin, thread)
      }
      if shelf == .settled {
        action("Unsettle Thread", .unsettle, thread)
      } else {
        action("Settle Thread", .settle, thread)
      }
      if shelf == .snoozed {
        action("Wake Thread", .unsnooze, thread)
      } else {
        Menu("Snooze") {
          SnoozeMenuItems(snooze: { run(.snooze(until: $0), thread) }, custom: { customSnoozing = thread })
        }
      }
      Divider()
      Button("Rename Thread…") {
        renameText = thread.title
        renaming = thread
      }
      action("Regenerate Title", .regenerateTitle, thread)
      action("Mark as Unread", .markUnread, thread)
      Divider()
      Menu("Copy") {
        if let path = thread.worktreePath ?? workspaceRoot(of: thread) {
          Button("Path") { copy(path) }
        }
        if let branch = thread.branch { Button("Branch") { copy(branch) } }
        Button("Thread ID") { copy(thread.threadId) }
      }
      Button("Project Settings…") { NotificationCenter.default.post(name: .showSettings, object: SettingsPage.projects) }
      Divider()
      action("Archive Thread", .archive, thread)
      Button(ClientSettings.confirmThreadDelete ? "Delete Thread…" : "Delete Thread", role: .destructive) {
        if ClientSettings.confirmThreadDelete {
          deleting = thread
        } else {
          Task { await state.environment(thread.environment)?.perform(.delete, threadId: thread.threadId) }
        }
      }
    }
  }

  private func workspaceRoot(of thread: ThreadRow) -> String? {
    thread.projectId.flatMap { state.environment(thread.environment)?.project($0)?["workspaceRoot"]?.string }
  }

  private func copy(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
  }

  private func action(_ title: String, _ action: ThreadAction, _ thread: ThreadRow) -> some View {
    Button(title) { run(action, thread) }
  }

  private func run(_ action: ThreadAction, _ thread: ThreadRow) {
    if let ask = ThreadActionConfirmation.needed(
      for: action, title: thread.title, environment: thread.environment, threadId: thread.threadId)
    {
      confirming = ask
    } else {
      Task { await state.environment(thread.environment)?.perform(action, threadId: thread.threadId) }
    }
  }

  /// The section with only threads whose title matches the query, or nil when none do.
  private func filtered(_ section: ProjectSection) -> ProjectSection? {
    guard !query.isEmpty else { return section }
    let keep = { (rows: [ThreadRow]) in rows.filter { $0.title.localizedStandardContains(query) } }
    let shown = ProjectSection(
      id: section.id, title: section.title, representative: section.representative, members: section.members,
      otherEnvironments: section.otherEnvironments, pinned: keep(section.pinned), working: keep(section.working),
      active: keep(section.active), snoozed: keep(section.snoozed), settled: keep(section.settled))
    return shown.threadCount > 0 ? shown : nil
  }

  /// Sidebar.tsx `routeThreadOnly`: a closed shelf still shows the open thread.
  private func shown(_ rows: [ThreadRow], open: Bool) -> [ThreadRow] {
    open ? rows : rows.filter { $0.id == state.selectionTag }
  }

  /// Threads in on-screen order: collapsed projects and closed shelves hide theirs.
  private var visibleRows: [ThreadRow] {
    let collapsed = Set(collapsedProjects.split(separator: "\n").map(String.init))
    return state.sidebar.compactMap(filtered).flatMap { section -> [ThreadRow] in
      guard !collapsed.contains(section.id) || !query.isEmpty else { return [] }
      let working = shelfToggles.contains("working|\(section.id)") ? [] : section.working
      let snoozed = shown(section.snoozed, open: !query.isEmpty || shelfToggles.contains("snoozed|\(section.id)"))
      let settled = shown(section.settled, open: !query.isEmpty || shelfToggles.contains("settled|\(section.id)"))
      return section.pinned + working + section.active + snoozed + settled
    }
  }

  /// Expands the project holding the selected thread and scrolls to it, as the
  /// web reveals the route's thread (a new thread in a collapsed project, say).
  private func reveal(proxy: ScrollViewProxy) {
    guard let tag = pendingReveal else { return }
    guard let section = state.sidebar.first(where: { section in
      (section.pinned + section.working + section.active + section.snoozed + section.settled).contains { $0.id == tag }
    }) else { return }
    pendingReveal = nil
    var ids = Set(collapsedProjects.split(separator: "\n").map(String.init))
    if ids.remove(section.id) != nil { collapsedProjects = ids.sorted().joined(separator: "\n") }
    if shelfToggles.contains("working|\(section.id)"), section.working.contains(where: { $0.id == tag }) {
      shelfToggles.remove("working|\(section.id)")
    }
    DispatchQueue.main.async { proxy.scrollTo(tag) }
  }

  /// Opens the next or previous visible thread; stops at either end, like a list.
  private func move(_ delta: Int, proxy: ScrollViewProxy) {
    let rows = visibleRows
    guard !rows.isEmpty else { return }
    let index = state.selectionTag.flatMap { tag in rows.firstIndex { $0.id == tag } }
    let next = index.map { min(max($0 + delta, 0), rows.count - 1) } ?? (delta > 0 ? 0 : rows.count - 1)
    guard next != index else { return }
    state.open(rows[next])
    proxy.scrollTo(rows[next].id)
  }

  private func toggleShelf(_ key: String) {
    if shelfToggles.contains(key) { shelfToggles.remove(key) } else { shelfToggles.insert(key) }
  }

  private func toggleProject(_ id: String) {
    var ids = Set(collapsedProjects.split(separator: "\n").map(String.init))
    if ids.contains(id) { ids.remove(id) } else { ids.insert(id) }
    collapsedProjects = ids.sorted().joined(separator: "\n")
  }

  private func setColor(_ color: UInt32?, for id: String) {
    var colors = ProjectTint.decode(projectColors)
    colors[id] = color
    projectColors = ProjectTint.encode(colors)
  }

  /// A local server can use this Mac's folder picker; a remote one needs its own path.
  private func addProject(_ model: AppModel) {
    projectTarget = model
    guard model.serverIsLocal else {
      projectPath = ""
      addingProject = true
      return
    }
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.prompt = "Add Project"
    if state.environments.count > 1 { panel.message = "Add a project on \(state.label(model))" }
    // After the server dialog has closed, so the panel is not opened under it.
    DispatchQueue.main.async {
      if panel.runModal() == .OK, let url = panel.url {
        Task { await model.addProject(path: url.path, title: nil) }
      }
    }
  }

  private func drop(_ dragged: String, onto target: ThreadRow, in rows: [ThreadRow], section: ProjectSection, pinned: Bool)
    -> Bool
  {
    dropTarget = nil
    guard let from = rows.firstIndex(where: { $0.id == dragged }), let to = rows.firstIndex(where: { $0.id == target.id }),
      from != to
    else { return false }
    move(rows, from: [from], to: to > from ? to + 1 : to, section: section, pinned: pinned)
    return true
  }

  /// Order keys live on each environment's threads, so a grouped section
  /// reorders only the moved thread's environment.
  private func move(_ rows: [ThreadRow], from: IndexSet, to: Int, section: ProjectSection, pinned: Bool) {
    guard let moved = from.first.map({ rows[$0] }), let model = state.environment(moved.environment) else { return }
    var ordered = rows
    ordered.move(fromOffsets: from, toOffset: to)
    let ids = ordered.filter { $0.environment == moved.environment }.map(\.threadId)
    let projectIds = Set(section.members.filter { $0.environment == moved.environment }.map(\.projectId))
    Task { await model.reorder(projectIds: projectIds, pinned: pinned, orderedIds: ids, movedId: moved.threadId) }
  }

  static func tomorrowMorning() -> Date {
    let calendar = Calendar.current
    let tomorrow = calendar.date(byAdding: .day, value: 1, to: Date())!
    return calendar.date(bySettingHour: 9, minute: 0, second: 0, of: tomorrow)!
  }
}

/// SidebarProjectGroup.tsx header: chevron, monogram, name; color and new-thread on hover.
struct ProjectHeader: View {
  let section: ProjectSection
  let expanded: Bool
  let color: UInt32?
  /// The color popover, also opened from the header's menu.
  @Binding var picking: Bool
  let toggle: () -> Void
  let newThread: () -> Void
  let setColor: (UInt32?) -> Void
  @State private var hovered = false

  var body: some View {
    let live = section.pinned.count + section.active.count + section.working.count
    HStack(spacing: 2) {
      Button(action: toggle) {
        HStack(spacing: Zoom.px(6)) {
          Image(systemName: "chevron.right")
            .font(.scaled(9, weight: .semibold))
            .foregroundStyle(Theme.mutedForeground.opacity(0.7))
            .rotationEffect(.degrees(expanded ? 90 : 0))
            .frame(width: Zoom.px(14))
          ProjectMonogram(name: section.title)
          Text(section.title)
            .font(.scaled(12, weight: .medium))
            .foregroundStyle(Theme.foreground.opacity(hovered ? 1 : 0.85))
            .lineLimit(1)
          if !section.otherEnvironments.isEmpty {
            Image(systemName: "server.rack").font(.scaled(9)).foregroundStyle(Theme.mutedForeground)
              .help("Also on \(section.otherEnvironments.joined(separator: ", "))")
          }
          Spacer(minLength: 0)
          if !expanded, live > 0 {
            Text("\(live)").font(Theme.Text.xs).monospacedDigit()
              .foregroundStyle(Theme.mutedForeground.opacity(0.7)).padding(.trailing, Zoom.px(4))
          }
        }
        .padding(.leading, Zoom.px(6))
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      // Out of the layout until hovered, so the count sits flush right and
      // slides left to make room, instead of leaving a gap for hidden buttons.
      if hovered || picking {
        HStack(spacing: 2) {
          SidebarIconButton(icon: "paintpalette", label: "Project color", size: 24) { picking = true }
            .popover(isPresented: $picking, arrowEdge: .bottom) {
              ProjectColorPanel(name: section.title, color: color, setColor: setColor)
            }
          SidebarIconButton(icon: "square.and.pencil", label: "New thread in \(section.title)", size: 24, action: newThread)
        }
        .transition(.opacity.combined(with: .move(edge: .trailing)))
      }
    }
    .padding(.trailing, Zoom.px(4))
    .frame(height: Zoom.px(32))
    .clipped()
    .animation(.easeOut(duration: 0.15), value: hovered || picking)
    .onHover { hovered = $0 }
  }
}

struct ProjectColorPanel: View {
  let name: String
  let color: UInt32?
  let setColor: (UInt32?) -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: Zoom.px(10)) {
      Text(name).font(.scaled(12, weight: .medium)).lineLimit(1)
        .padding(.horizontal, Zoom.px(8)).frame(maxWidth: .infinity, minHeight: Zoom.px(32), alignment: .leading)
        .background(
          Color(hex: color ?? 0x3B82F6).opacity(ProjectTint.opacity), in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
      HStack(spacing: Zoom.px(6)) {
        ForEach(ProjectTint.presets, id: \.self) { preset in
          Button { setColor(preset) } label: {
            Circle().fill(Color(hex: preset)).frame(width: Zoom.px(20), height: Zoom.px(20))
              .overlay { Circle().strokeBorder(Theme.foreground.opacity(color == preset ? 0.8 : 0.1), lineWidth: color == preset ? 2 : 1) }
              .contentShape(Circle())
          }
          .buttonStyle(.plain)
          .accessibilityLabel("Use #\(String(preset, radix: 16))")
        }
      }
      Button {
        setColor(nil)
      } label: {
        Label("Clear color", systemImage: "xmark").font(Theme.Text.xs)
      }
      .buttonStyle(.plain)
      .foregroundStyle(Theme.mutedForeground)
      .disabled(color == nil)
    }
    .padding(Zoom.px(12))
    .frame(width: Zoom.px(232))
  }
}

/// `CollapsibleSectionHeader` tone "muted": label, hairline, chevron.
struct ShelfDivider: View {
  let label: String
  let count: Int
  let expanded: Bool
  /// The snoozed shelf reads in the info tone.
  var tint = Theme.mutedForeground.opacity(0.6)
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      HStack(spacing: Zoom.px(8)) {
        Text(expanded ? label : "\(label) (\(count))")
        Rectangle().fill(Theme.border.opacity(0.6)).frame(height: 1)
        Image(systemName: "chevron.down")
          .font(.scaled(9, weight: .semibold))
          .rotationEffect(.degrees(expanded ? 0 : 180))
      }
      .font(.scaled(12, weight: .medium))
      .foregroundStyle(tint)
      .padding(.horizontal, Zoom.px(8))
      .frame(height: Zoom.px(32))
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .padding(.horizontal, 2)
  }
}

struct SidebarFooter: View {
  let model: AppModel
  let addServer: () -> Void
  @State private var showingUsage = false

  var body: some View {
    VStack(alignment: .leading, spacing: Zoom.px(4)) {
      // An open thread shows the drop in its reconnecting banner instead.
      if case .failed(let message) = model.phase, model.thread == nil {
        Text(message).font(Theme.Text.xs).foregroundStyle(Theme.error)
      }
      HStack(spacing: 0) {
        SidebarIconButton(icon: "gearshape", label: "Settings") {
          NotificationCenter.default.post(name: .showSettings, object: nil)
        }
        SidebarIconButton(icon: "arrow.triangle.pull", label: "Pull requests") {
          NotificationCenter.default.post(name: .showPullRequests, object: nil)
        }
        SidebarIconButton(icon: "chart.bar", label: "Usage") { showingUsage = true }
        Spacer()
        SidebarIconButton(icon: "archivebox", label: "Archived threads") {
          NotificationCenter.default.post(name: .showArchived, object: nil)
        }
        SidebarIconButton(icon: "server.rack", label: "Add another server", action: addServer)
      }
    }
    .padding(Zoom.px(8))
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Theme.sidebar)
    .sheet(isPresented: $showingUsage) {
      VStack(alignment: .trailing) {
        UsageSettingsView(model: model)
        Button("Done") { showingUsage = false }.keyboardShortcut(.defaultAction)
      }
      .padding()
      .frame(minWidth: Zoom.px(560), minHeight: Zoom.px(440))
    }
  }
}

/// Sidebar.tsx compact row: status glyph, title, PR badge, relative time.
struct ThreadRowView: View, Equatable {
  let thread: ThreadRow
  let time: String
  let shelf: Shelf
  let active: Bool
  /// The hover actions sit where the time is.
  var hidesTime = false
  @State private var hovered = false

  nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.thread == rhs.thread && lhs.time == rhs.time && lhs.shelf == rhs.shelf && lhs.active == rhs.active
      && lhs.hidesTime == rhs.hidesTime
  }

  var body: some View {
    let recedes = RowStatus.recedes(thread, active: active)
    let settled = shelf == .settled
    HStack(spacing: Zoom.px(8)) {
      leading
      Text(thread.title)
        .font(.scaled(13, weight: recedes ? .regular : .medium))
        .foregroundStyle(titleColor(recedes: recedes))
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
      if shelf == .pinned {
        Image(systemName: "pin").font(.scaled(10)).foregroundStyle(Theme.mutedForeground.opacity(0.65))
          .accessibilityLabel("Pinned")
      }
      if shelf == .snoozed {
        Image(systemName: "moon.zzz").font(.scaled(10)).foregroundStyle(Theme.info).accessibilityLabel("Snoozed")
      }
      if thread.subagents > 0 {
        Label("\(thread.subagents)", systemImage: "arrow.triangle.branch").labelStyle(.titleAndIcon)
          .font(Theme.Text.xs).monospacedDigit().foregroundStyle(Theme.mutedForeground)
          .help("\(thread.subagents) subagents")
      }
      if let pr = thread.pullRequest {
        HStack(spacing: 2) {
          Image(systemName: pr.icon).font(.scaled(10))
          Text(pr.text).font(Theme.Text.xs).monospacedDigit()
        }
        .foregroundStyle(pr.color)
      }
      Text(time)
        .font(Theme.Text.xs).monospacedDigit()
        .foregroundStyle(Theme.mutedForeground.opacity(settled && !hovered ? 0.7 : 1))
        .frame(minWidth: Zoom.px(hidesTime ? 44 : 28), alignment: .trailing)
        .opacity(hidesTime ? 0 : 1)
    }
    .padding(.leading, Zoom.px(10))
    .padding(.trailing, Zoom.px(8))
    .frame(height: Zoom.px(32))
    .background(hovered ? Theme.sidebarRowHover : .clear, in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
    .overlay(alignment: .leading) {
      if active {
        UnevenRoundedRectangle(bottomTrailingRadius: 2, topTrailingRadius: 2).fill(Theme.success).frame(width: Zoom.px(4), height: Zoom.px(20))
      }
    }
    .contentShape(Rectangle())
    .accessibilityElement(children: .combine)
    .onHover { hovered = $0 }
  }

  @ViewBuilder private var leading: some View {
    if let glyph = RowStatus.glyph(thread) {
      Image(systemName: glyph.icon).font(.scaled(12, weight: .medium)).foregroundStyle(glyph.color)
        .frame(width: Zoom.px(14), height: Zoom.px(14)).help(glyph.label).accessibilityLabel(glyph.label)
    } else {
      Circle().fill(Theme.mutedForeground.opacity(0.35)).frame(width: Zoom.px(4), height: Zoom.px(4)).frame(width: Zoom.px(14), height: Zoom.px(14))
        .accessibilityHidden(true)
    }
  }

  /// Sidebar.tsx title tones: "settle" rows (live shelves) and "unsettle" rows (settled shelf).
  private func titleColor(recedes: Bool) -> Color {
    if shelf == .settled {
      if hovered || active || thread.status == "input" { return Theme.foreground }
      return thread.unread && !recedes ? Theme.mutedForeground : Theme.mutedForeground.opacity(0.7)
    }
    if recedes { return Theme.mutedForeground }
    if thread.unread || thread.status == "input" { return Theme.foreground }
    return Theme.foreground.opacity(thread.status == "failed" ? 0.95 : 0.9)
  }
}

/// The split view keeps the sidebar's current width when the zoom changes,
/// so zoomed rows would clip; scale the divider by the same ratio instead.
@MainActor enum SidebarColumn {
  static func rescale(by ratio: CGFloat) {
    guard let root = NSApplication.shared.windows.first(where: \.isVisible)?.contentView,
      let split = outermostSplitView(in: root), let sidebar = split.arrangedSubviews.first
    else { return }
    split.setPosition((sidebar.frame.width * ratio).rounded(), ofDividerAt: 0)
  }

  private static func outermostSplitView(in root: NSView) -> NSSplitView? {
    var queue = [root]
    while !queue.isEmpty {
      let view = queue.removeFirst()
      if let split = view as? NSSplitView, split.isVertical { return split }
      queue += view.subviews
    }
    return nil
  }
}

/// threadSettled.ts `resolveSnoozePresets`: an hour, three hours, this evening
/// (when more than an hour away), tomorrow 9:00, and next Monday 9:00.
struct SnoozePreset {
  let label: String
  let when: String
  let until: Date

  static func all(now: Date, calendar: Calendar = .current) -> [SnoozePreset] {
    let time = { (date: Date) in date.formatted(date: .omitted, time: .shortened) }
    let at = { (day: Date, hour: Int) in calendar.date(bySettingHour: hour, minute: 0, second: 0, of: day) ?? day }
    let hour = now.addingTimeInterval(3600)
    let threeHours = now.addingTimeInterval(3 * 3600)
    var presets = [
      SnoozePreset(label: "In 1 hour", when: time(hour), until: hour),
      SnoozePreset(label: "In 3 hours", when: time(threeHours), until: threeHours),
    ]
    let evening = at(now, 18)
    if evening.timeIntervalSince(now) > 3600 {
      presets.append(SnoozePreset(label: "This evening", when: time(evening), until: evening))
    }
    let tomorrow = at(calendar.date(byAdding: .day, value: 1, to: now) ?? now, 9)
    presets.append(SnoozePreset(label: "Tomorrow", when: time(tomorrow), until: tomorrow))
    let weekday = calendar.component(.weekday, from: now)  // Sunday = 1, Monday = 2
    let daysUntilMonday = (2 - weekday + 7) % 7 == 0 ? 7 : (2 - weekday + 7) % 7
    let nextWeek = at(calendar.date(byAdding: .day, value: daysUntilMonday, to: now) ?? now, 9)
    if nextWeek != tomorrow {
      let day = nextWeek.formatted(.dateTime.weekday(.abbreviated))
      presets.append(SnoozePreset(label: "Next week", when: "\(day) \(time(nextWeek))", until: nextWeek))
    }
    return presets
  }
}
