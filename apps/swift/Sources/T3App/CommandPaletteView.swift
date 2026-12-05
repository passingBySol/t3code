import AppKit
import SwiftUI
import T3Core

/// ⌘K: search commands, projects and threads; nested pages for "New thread
/// in...", themes and appearance (CommandPalette.tsx, CommandPaletteContent.tsx).
struct CommandPaletteView: View {
  let state: AppState
  @Bindable var session: PaletteSession
  let close: () -> Void
  @State private var threadCache = ThreadItemCache()
  @State private var listHeight: CGFloat = 0

  private var catalog: PaletteCatalog {
    PaletteCatalog(state: state)
  }

  private var page: PalettePage? { session.stack.last?.page }
  private var actionsOnly: Bool { session.query.hasPrefix(">") }
  /// Content search runs at the root, outside the `>` actions filter.
  private var threadSearchQuery: String {
    page == nil && !actionsOnly ? session.query.trimmingCharacters(in: .whitespacesAndNewlines) : ""
  }

  private var searchPending: Bool {
    threadSearchQuery.count >= 2 && session.matchesQuery != threadSearchQuery
  }

  private var groups: [PaletteGroup] {
    let catalog = catalog
    if let page {
      return PaletteSearch.filter(page.groups, query: session.query, inPage: true, projects: [], threads: [])
    }
    let threads = threadCache.items(catalog: catalog, state: state, session: session)
    var root: [PaletteGroup] = []
    let actions = catalog.actionItems
    if !actions.isEmpty { root.append(PaletteGroup(id: "actions", label: "Actions", items: actions)) }
    let recent = Array(threads.prefix(PaletteCatalog.recentThreadLimit))
    if !recent.isEmpty { root.append(PaletteGroup(id: "recent-threads", label: "Recent Threads", items: recent)) }
    let searching = !PaletteSearch.normalize(session.query).isEmpty && !actionsOnly
    return PaletteSearch.filter(
      root, query: session.query, inPage: false, projects: searching ? catalog.projectSearchItems : [],
      threads: searching ? threads : [])
  }

  var body: some View {
    let groups = groups
    let enabled = groups.flatMap(\.items).filter { !$0.disabled }
    // The panel is 420 points at most, as the web's `max-h-105`; the list gets what the field and footer leave.
    panel(groups: groups, enabled: enabled, maxList: min(Zoom.px(420) - Zoom.px(96), session.windowHeight * 0.7))
      .frame(maxWidth: .infinity)
      .font(Theme.Text.sm)
    .task(id: threadSearchQuery) { await searchThreads(threadSearchQuery) }
    .shortcutHandlers(handlers(enabled: enabled), modal: true)
  }

  private func panel(groups: [PaletteGroup], enabled: [PaletteItem], maxList: CGFloat) -> some View {
    VStack(spacing: 0) {
      HStack(spacing: Zoom.px(8)) {
        if page != nil {
          Button(action: session.pop) {
            Image(systemName: "arrow.left").font(.scaled(14, weight: .medium))
          }
          .buttonStyle(.plain).foregroundStyle(.secondary).help("Back")
        } else {
          Image(systemName: "magnifyingglass").font(.scaled(14, weight: .medium)).foregroundStyle(.secondary)
            .accessibilityHidden(true)
        }
        PaletteSearchField(
          text: $session.query, placeholder: page == nil ? "Search commands, projects, and threads..." : "Search...",
          onKey: { key(key: $0, enabled: enabled) })
      }
      .padding(.horizontal, Zoom.px(14))
      .frame(height: Zoom.px(48))
      .onChange(of: session.query) { session.highlighted = nil }
      Divider()
      results(groups: groups, enabled: enabled, maxList: maxList)
      Divider()
      footer
    }
    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Zoom.px(14)))
    .overlay { RoundedRectangle(cornerRadius: Zoom.px(14)).strokeBorder(Color.primary.opacity(0.1)) }
    .clipShape(RoundedRectangle(cornerRadius: Zoom.px(14)))
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Command palette")
  }

  @ViewBuilder private func results(groups: [PaletteGroup], enabled: [PaletteItem], maxList: CGFloat) -> some View {
    if groups.isEmpty {
      Text(
        searchPending
          ? "Searching thread messages…" : actionsOnly ? "No matching actions." : "No matching commands, projects, or threads."
      )
      .foregroundStyle(.secondary)
      .frame(maxWidth: .infinity)
      .padding(.vertical, Zoom.px(36))
    } else {
      ScrollViewReader { proxy in
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(groups) { group in
              Text(group.label)
                .font(.scaled(11, weight: .semibold)).foregroundStyle(.secondary)
                .padding(.horizontal, Zoom.px(8)).padding(.top, Zoom.px(8)).padding(.bottom, Zoom.px(4))
                .accessibilityAddTraits(.isHeader)
              ForEach(group.items) { item in
                PaletteRow(item: item, highlighted: session.highlighted == item.id) { execute(item) }
                  .id(item.id)
                  .onContinuousHover { phase in
                    // Rows scrolling under a still pointer do not take the highlight.
                    if case .active = phase, !item.disabled, PointerMoves.shared.moved() { session.highlighted = item.id }
                  }
              }
            }
          }
          .padding(Zoom.px(6))
          .onGeometryChange(for: CGFloat.self, of: \.size.height) { listHeight = $0 }
        }
        .frame(height: min(listHeight, maxList))
        .onChange(of: session.highlighted) { _, id in
          guard session.scrollOnHighlight, let id else { return }
          session.scrollOnHighlight = false
          proxy.scrollTo(id)
        }
      }
    }
  }

  private var footer: some View {
    HStack(spacing: Zoom.px(14)) {
      HStack(spacing: Zoom.px(4)) {
        KeyHint(symbol: "arrow.up")
        KeyHint(symbol: "arrow.down")
        Text("Navigate")
      }
      HStack(spacing: Zoom.px(4)) { KeyHint(text: "Enter"); Text("Select") }
      if page != nil { HStack(spacing: Zoom.px(4)) { KeyHint(text: "Backspace"); Text("Back") } }
      HStack(spacing: Zoom.px(4)) { KeyHint(text: "Esc"); Text("Close") }
      Spacer(minLength: 0)
    }
    .font(.scaled(12, weight: .medium))
    .foregroundStyle(.secondary)
    .padding(.horizontal, Zoom.px(14))
    .frame(height: Zoom.px(36))
    .background(Color.primary.opacity(0.03))
  }

  // MARK: Behavior

  private func key(key: PaletteSearchField.Key, enabled: [PaletteItem]) -> Bool {
    switch key {
    case .escape:
      close()
    case .backspaceWhenEmpty:
      guard page != nil else { return false }
      session.pop()
    case .enter:
      let id = session.highlighted ?? enabled.first?.id
      if let item = enabled.first(where: { $0.id == id }) { execute(item) }
    case .up, .down:
      guard !enabled.isEmpty else { return true }
      let current = enabled.firstIndex { $0.id == session.highlighted }
      let next: Int =
        switch (key, current) {
        case (.down, nil): 0
        case (.up, nil): enabled.count - 1
        case (.down, let index?): (index + 1) % enabled.count
        case (_, let index?): (index - 1 + enabled.count) % enabled.count
        default: 0
        }
      session.scrollOnHighlight = true
      session.highlighted = enabled[next].id
    }
    return true
  }

  private func execute(_ item: PaletteItem) {
    guard !item.disabled else { return }
    switch item.action {
    case .page(let page): session.push(page)
    case .run(let run):
      close()
      run()
    }
  }

  /// Commands while open (CommandPalette.tsx `handleKeyDown` and the window listener).
  /// The scope is modal, so the window's other commands wait until it closes.
  private func handlers(enabled: [PaletteItem]) -> [String: () -> Bool] {
    let runShortcut = { (command: String) -> Bool in
      if let item = enabled.first(where: { $0.shortcut == command }) { execute(item) }
      return true
    }
    var handlers: [String: () -> Bool] = [
      "commandPalette.toggle": {
        close()
        return true
      },
      "chat.new": { runShortcut("chat.new") },
      "chat.newLocal": { runShortcut("chat.newLocal") },
      "theme.select": {
        session.reset(catalog.themePage)
        return true
      },
      "appearance.cycle": {
        let modes = ["system", "light", "dark"]
        let current = UserDefaults.standard.string(forKey: "appearance") ?? "system"
        ThemeStore.shared.setAppearance(modes[((modes.firstIndex(of: current) ?? 0) + 1) % modes.count])
        return true
      },
      "usage.open": {
        close()
        NotificationCenter.default.post(name: .showSettings, object: SettingsPage.usage)
        return true
      },
    ]
    for command in ["chat.find", "thread.copyReference"] {
      handlers[command] = {
        guard let item = catalog.actionItems.first(where: { $0.shortcut == command }) else { return true }
        execute(item)
        return true
      }
    }
    for index in 1...9 { handlers["thread.jump.\(index)"] = { runShortcut("thread.jump.\(index)") } }
    return handlers
  }

  /// useThreadSearch: 200 ms after typing stops, at two characters or more, on every live environment.
  private func searchThreads(_ query: String) async {
    guard query.count >= 2 else { return }
    try? await Task.sleep(for: .milliseconds(200))
    if Task.isCancelled { return }
    var found: [String: AppModel.SearchMatch] = [:]
    for model in state.environments where model.phase == .live {
      for match in await model.searchThreads(query) where found["\(model.key)|\(match.threadId)"] == nil {
        found["\(model.key)|\(match.threadId)"] = match
      }
    }
    if Task.isCancelled { return }
    session.matches = found
    session.matchesQuery = query
  }
}

/// Thread items are the palette's biggest list; they rebuild only when the
/// sidebar, the selection or the content matches change, not per keystroke.
@MainActor final class ThreadItemCache {
  private var key: (sidebar: [ProjectSection], selection: String?, query: String)?
  private var cached: [PaletteItem] = []

  func items(catalog: PaletteCatalog, state: AppState, session: PaletteSession) -> [PaletteItem] {
    let next = (state.sidebar, state.selectionTag, session.matchesQuery)
    if let key, key.sidebar == next.0, key.selection == next.1, key.query == next.2 { return cached }
    key = next
    cached = catalog.threadItems(matches: session.matches, query: session.matchesQuery)
    return cached
  }
}

/// Whether the pointer moved since the last hover event.
@MainActor final class PointerMoves {
  static let shared = PointerMoves()
  private var last = CGPoint(x: -1, y: -1)

  /// A palette opening under a still pointer does not highlight the row there.
  func reset() { last = NSEvent.mouseLocation }

  func moved() -> Bool {
    let location = NSEvent.mouseLocation
    defer { last = location }
    return location != last
  }
}

private struct KeyHint: View {
  var symbol: String?
  var text: String?

  var body: some View {
    Group {
      if let symbol { Image(systemName: symbol).font(.scaled(9, weight: .bold)) } else { Text(text ?? "") }
    }
    .font(.scaled(11, weight: .medium))
    .foregroundStyle(.primary)
    .padding(.horizontal, Zoom.px(5))
    .frame(minWidth: Zoom.px(20), minHeight: Zoom.px(20))
    .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: Zoom.px(4)))
  }
}
