import AppKit
import SwiftUI
import T3Core
import T3Net
import UniformTypeIdentifiers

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

/// Tier 2, Mail's message list: the selected source's threads, lazily, in a
/// native list. Each action goes to the environment that owns the row.
struct SidebarView: View {
  let state: AppState
  @AppStorage("sidebar.source") private var sourceRaw = "all"
  @State private var query = ""
  @State private var filter = ThreadListFilter.all
  /// "<shelf>|<section>" for shelves opened (snoozed, settled) or closed (working).
  @State private var shelfToggles: Set<String> = []
  @State private var renaming: ThreadRow?
  @State private var renameText = ""
  @State private var deleting: ThreadRow?
  @State private var confirming: ThreadActionConfirmation?
  @State private var showingArchived = false
  @State private var showingPullRequests = false
  @State private var customSnoozing: ThreadRow?
  @State private var hoverCard = ThreadHoverCard()

  private var source: SidebarSource { SidebarSource(raw: sourceRaw) }
  private var section: ProjectSection? {
    if case .project(let id) = source { state.sidebar.first { $0.id == id } } else { nil }
  }

  /// One list item: a thread under its shelf, or a shelf's collapsible divider.
  private enum Item: Identifiable {
    case thread(ThreadRow, Shelf)
    case shelf(label: String, count: Int, key: String, expanded: Bool)

    var id: String {
      switch self {
      case .thread(let row, _): row.id
      case .shelf(_, _, let key, _): "shelf|\(key)"
      }
    }
  }

  private func keep(_ rows: [ThreadRow]) -> [ThreadRow] {
    rows.filter { filter.keeps($0) && (query.isEmpty || $0.title.localizedStandardContains(query)) }
  }

  /// A project lists pinned, working and active threads, then its snoozed and
  /// settled shelves, closed unless searching or holding the open thread.
  private var items: [Item] {
    guard let section else { return keep(source.threads(in: state.sidebar)).map { .thread($0, .active) } }
    let searching = !query.isEmpty
    var items = keep(section.pinned).map { Item.thread($0, .pinned) }
    let working = keep(section.working)
    if !working.isEmpty {
      let open = !shelfToggles.contains("working|\(section.id)")
      items.append(.shelf(label: "Working", count: working.count, key: "working|\(section.id)", expanded: open))
      if open { items += working.map { .thread($0, .active) } }
    }
    items += keep(section.active).map { .thread($0, .active) }
    for (label, shelf, rows) in [("Snoozed", Shelf.snoozed, section.snoozed), ("Settled", .settled, section.settled)] {
      let rows = keep(rows)
      guard !rows.isEmpty else { continue }
      let key = "\(label.lowercased())|\(section.id)"
      let open = searching || shelfToggles.contains(key)
      items.append(.shelf(label: label, count: rows.count, key: key, expanded: open))
      // Sidebar.tsx `routeThreadOnly`: a closed shelf still shows the open thread.
      items += rows.filter { open || $0.id == state.selectionTag }.map { .thread($0, shelf) }
    }
    return items
  }

  private var title: String {
    switch source {
    case .all: "All Threads"
    case .attention: "Needs Attention"
    case .running: "Running"
    case .pinned: "Pinned"
    case .project: section?.title ?? "Project"
    }
  }

  /// "8 threads · This Mac · 1 running".
  private var subtitle: String {
    let rows = section?.everyThread ?? source.threads(in: state.sidebar)
    var parts = ["\(rows.count) thread\(rows.count == 1 ? "" : "s")"]
    if let section, let owner = state.owner(of: section) { parts.append(state.label(owner)) }
    let running = rows.filter(\.running).count
    if running > 0 { parts.append("\(running) running") }
    return parts.joined(separator: " · ")
  }

  private func projectTitle(of thread: ThreadRow) -> String? {
    guard source.isSmartList else { return nil }
    return state.sidebar.first { $0.everyThread.contains { $0.id == thread.id } }?.title
  }

  /// The first rows the list shows, the ones a click is likely to open next. A
  /// running thread changes too often to keep a copy of.
  private func prefetchable(_ items: [Item]) -> [ThreadRow] {
    Array(items.compactMap { if case .thread(let row, _) = $0, !row.running { row } else { nil } }.prefix(20))
  }

  var body: some View {
    let items = items
    VStack(spacing: 0) {
      ThreadListHeader(title: title, subtitle: subtitle, filter: $filter, newThread: newThread) { AnyView(moreMenu) }
      ThreadSearchField(query: $query) { move($0, in: items) }
      ScrollViewReader { proxy in
        // One shared minute tick for every relative time; rows only repaint when their label changes.
        TimelineView(.everyMinute) { context in
          List(selection: Binding(get: { state.selectionTag }, set: { state.select(tag: $0) })) {
            ForEach(items) { item in
              switch item {
              case .thread(let thread, let shelf): row(thread, shelf, now: context.date)
              case .shelf(let label, let count, let key, let expanded):
                ShelfDivider(label: label, count: count, expanded: expanded) { toggleShelf(key) }
                  .listRowSeparator(.hidden)
                  .selectionDisabled()
              }
            }
            .onMove(perform: reorderable ? { move(items, from: $0, to: $1) } : nil)
            if items.isEmpty {
              Text(query.isEmpty && filter == .all ? "No threads" : "No threads found")
                .font(Theme.Text.xs).foregroundStyle(.secondary).selectionDisabled()
            }
          }
          .listStyle(.inset)
          .scrollContentBackground(.hidden)
          .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { hoverCard.rowWidth = $0 }
        }
        .onChange(of: state.selectionTag) { _, tag in reveal(tag, proxy: proxy) }
      }
    }
    .task(id: prefetchable(items).map(\.id).sorted()) {
      // Waits out quick hops between lists before fetching what this one shows.
      guard (try? await Task.sleep(for: .milliseconds(600))) != nil else { return }
      for (key, rows) in Dictionary(grouping: prefetchable(items), by: \.environment) {
        state.environment(key)?.prefetch(rows.map(\.threadId))
      }
    }
    .background(Theme.background.ignoresSafeArea())
    .safeAreaInset(edge: .bottom, spacing: 0) {
      if let model = state.environments.first(where: { $0.undoNotice != nil }) {
        UndoNotice(model: model).padding(Zoom.px(8))
      }
    }
    .modifier(threadDialogs)
    .onDisappear { hoverCard.tearDown() }
    .onChange(of: state.sidebar, initial: true) { resolveStaleSource() }
    .onReceive(NotificationCenter.default.publisher(for: .showArchived)) { _ in showingArchived = true }
    .onReceive(NotificationCenter.default.publisher(for: .showPullRequests)) { _ in showingPullRequests = true }
  }

  /// Drag to reorder: a project's pinned and active threads, when not filtered.
  private var reorderable: Bool { section != nil && query.isEmpty && filter == .all }

  @ViewBuilder private var moreMenu: some View {
    Button("Archived Threads…") { showingArchived = true }
    Button("Pull Requests…") { showingPullRequests = true }
    if section != nil {
      Divider()
      Button("Project Settings…") { NotificationCenter.default.post(name: .showSettings, object: SettingsPage.projects) }
    }
  }

  /// In a project, a draft there; in a smart list, the palette asks which project.
  private func newThread() {
    if let section {
      state.owner(of: section)?.startDraft(projectId: section.representative.projectId)
    } else {
      CommandPalettePresenter.shared.present(.newThreadIn, state: state)
    }
  }

  private func row(_ thread: ThreadRow, _ shelf: Shelf, now: Date) -> some View {
    MailThreadRow(
      thread: thread, time: RowTime.label(shelf == .settled ? thread.settledAt : thread.activityAt, now: now),
      shelf: shelf, project: projectTitle(of: thread), selected: thread.id == state.selectionTag
    )
    .equatable()
    .tag(thread.id)
    // Over the native highlight, which turns grey once focus leaves the list.
    .listRowBackground(
      thread.id == state.selectionTag
        ? RoundedRectangle(cornerRadius: Zoom.px(8)).fill(Color.accentColor).padding(.horizontal, Zoom.px(6)) : nil)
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
    // A row that changes shelves or scrolls out of the lazy list never reports `.ended`.
    .onDisappear { hoverCard.leave(thread.id) }
    .swipeActions(edge: .trailing) {
      switch shelf {
      case .settled: Button("Unsettle") { run(.unsettle, thread) }.tint(.blue)
      case .snoozed: Button("Wake") { run(.unsnooze, thread) }.tint(.blue)
      case .pinned, .active: Button("Settle") { run(.settle, thread) }.tint(.green)
      }
      Button("Archive") { run(.archive, thread) }.tint(.gray)
    }
    .swipeActions(edge: .leading) {
      Button(shelf == .pinned ? "Unpin" : "Pin") { run(shelf == .pinned ? .unpin : .pin, thread) }.tint(.orange)
    }
    .contextMenu { menu(thread, shelf) }
  }

  @ViewBuilder private func menu(_ thread: ThreadRow, _ shelf: Shelf) -> some View {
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

  /// A thread opened elsewhere (palette, notification, ⌘1…9) that this list
  /// does not hold switches the list to its project and opens its shelf.
  private func reveal(_ tag: String?, proxy: ScrollViewProxy) {
    guard let tag else { return }
    let listed = items.contains { $0.id == tag }
    if !listed, let home = state.sidebar.first(where: { $0.everyThread.contains { $0.id == tag } }) {
      if source.isSmartList || section?.id != home.id {
        sourceRaw = SidebarSource.project(home.id).raw
      }
      query = ""
      filter = .all
      if home.settled.contains(where: { $0.id == tag }) { shelfToggles.insert("settled|\(home.id)") }
      if home.snoozed.contains(where: { $0.id == tag }) { shelfToggles.insert("snoozed|\(home.id)") }
      shelfToggles.remove("working|\(home.id)")
    }
    DispatchQueue.main.async { proxy.scrollTo(tag) }
  }

  /// A project's group id changes once its repository is known (and with the
  /// grouping setting), so a saved one can go stale: fall back to the open
  /// thread's project, else every thread.
  private func resolveStaleSource() {
    guard case .project(let id) = source, !state.sidebar.isEmpty, !state.sidebar.contains(where: { $0.id == id }) else {
      return
    }
    let home = state.selectionTag.flatMap { tag in state.sidebar.first { $0.everyThread.contains { $0.id == tag } } }
    sourceRaw = home.map { SidebarSource.project($0.id).raw } ?? SidebarSource.all.raw
  }

  /// ↑/↓ from the search field: the next or previous listed thread; stops at either end.
  private func move(_ delta: Int, in items: [Item]) {
    let rows = items.compactMap { if case .thread(let row, _) = $0 { row } else { nil } }
    guard !rows.isEmpty else { return }
    let index = state.selectionTag.flatMap { tag in rows.firstIndex { $0.id == tag } }
    let next = index.map { min(max($0 + delta, 0), rows.count - 1) } ?? (delta > 0 ? 0 : rows.count - 1)
    guard next != index else { return }
    state.open(rows[next])
  }

  private func toggleShelf(_ key: String) {
    if shelfToggles.contains(key) { shelfToggles.remove(key) } else { shelfToggles.insert(key) }
  }

  /// Order keys live on each environment's threads, so a grouped section
  /// reorders only the moved thread's environment, within its own shelf.
  private func move(_ items: [Item], from: IndexSet, to: Int) {
    guard let section, let index = from.first, case .thread(let moved, let shelf) = items[index],
      shelf == .pinned || (shelf == .active && state.environment(moved.environment)?.canReorderActive == true),
      let model = state.environment(moved.environment)
    else { return }
    let peers = shelf == .pinned ? section.pinned : section.active
    var ordered = items.compactMap { item -> ThreadRow? in
      if case .thread(let row, let rowShelf) = item, rowShelf == shelf, peers.contains(row) { row } else { nil }
    }
    guard let from = ordered.firstIndex(of: moved) else { return }
    // `to` counts every list item; place the thread before the item now at `to`.
    let before = items[safe: to].flatMap { item -> ThreadRow? in if case .thread(let row, _) = item { row } else { nil } }
    ordered.remove(at: from)
    ordered.insert(moved, at: before.flatMap { ordered.firstIndex(of: $0) } ?? ordered.count)
    let ids = ordered.filter { $0.environment == moved.environment }.map(\.threadId)
    let projectIds = Set(section.members.filter { $0.environment == moved.environment }.map(\.projectId))
    Task { await model.reorder(projectIds: projectIds, pinned: shelf == .pinned, orderedIds: ids, movedId: moved.threadId) }
  }

  private var threadDialogs: ThreadDialogs {
    ThreadDialogs(
      state: state, renaming: $renaming, renameText: $renameText, deleting: $deleting, confirming: $confirming,
      showingArchived: $showingArchived, showingPullRequests: $showingPullRequests, customSnoozing: $customSnoozing,
      run: run)
  }

  static func tomorrowMorning() -> Date {
    let calendar = Calendar.current
    let tomorrow = calendar.date(byAdding: .day, value: 1, to: Date())!
    return calendar.date(bySettingHour: 9, minute: 0, second: 0, of: tomorrow)!
  }
}

/// The thread confirmations and sheets tier 2's menus open.
private struct ThreadDialogs: ViewModifier {
  let state: AppState
  @Binding var renaming: ThreadRow?
  @Binding var renameText: String
  @Binding var deleting: ThreadRow?
  @Binding var confirming: ThreadActionConfirmation?
  @Binding var showingArchived: Bool
  @Binding var showingPullRequests: Bool
  @Binding var customSnoozing: ThreadRow?
  let run: (ThreadAction, ThreadRow) -> Void

  func body(content: Content) -> some View {
    content
      .sheet(item: $customSnoozing) { thread in
        CustomSnoozeSheet(
          title: thread.title,
          snooze: { until in
            customSnoozing = nil
            run(.snooze(until: until), thread)
          },
          cancel: { customSnoozing = nil })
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
        SidebarIconButton(icon: "folder.badge.plus", label: "Add project") {
          NotificationCenter.default.post(name: .addProject, object: nil)
        }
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
