import AppKit
import SwiftUI
import T3Core

/// Settings replaces the window's sidebar and content, like the web's /settings
/// routes (SettingsSidebarNav.tsx). Order follows `SETTINGS_SECTION_LABELS`;
/// Usage, Diagnostics and Server are native pages the web reaches elsewhere.
enum SettingsPage: String, CaseIterable, Identifiable {
  case general, appearance, projects, keybindings, providers, integrations, scheduledTasks, sourceControl, storage
  case connections, archive, usage, diagnostics, server

  var id: String { rawValue }

  var title: String {
    switch self {
    case .general: "General"
    case .appearance: "Appearance"
    case .projects: "Projects"
    case .keybindings: "Keybindings"
    case .providers: "Providers"
    case .integrations: "Integrations"
    case .scheduledTasks: "Scheduled Tasks"
    case .sourceControl: "Source Control"
    case .storage: "Storage"
    case .connections: "Connections"
    case .archive: "Archive"
    case .usage: "Usage"
    case .diagnostics: "Diagnostics"
    case .server: "Server"
    }
  }

  var icon: String {
    switch self {
    case .general: "slider.horizontal.3"
    case .appearance: "paintpalette"
    case .projects: "macwindow"
    case .keybindings: "keyboard"
    case .providers: "cpu"
    case .integrations: "square.grid.2x2"
    case .scheduledTasks: "calendar.badge.clock"
    case .sourceControl: "arrow.triangle.branch"
    case .storage: "internaldrive"
    case .connections: "link"
    case .archive: "archivebox"
    case .usage: "chart.bar"
    case .diagnostics: "stethoscope"
    case .server: "server.rack"
    }
  }

  /// Extra words the sidebar search matches.
  var keywords: String {
    switch self {
    case .general: "model permissions worktree submodules usage limits settle streaming background notifications grouping"
    case .appearance: "theme dark light"
    case .projects: "name workspace defaults"
    case .keybindings: "shortcuts keys"
    case .providers: "codex claude cursor binary path home launch arguments models environment variables update"
    case .integrations: "browser"
    case .scheduledTasks: "schedule webhook cron"
    case .sourceControl: "git github token branch commit pull request review"
    case .storage: "database cleanup vacuum"
    case .connections: "pair devices qr link"
    case .archive: "archived threads"
    case .usage: "cost tokens"
    case .diagnostics: "processes traces telemetry otlp"
    case .server: "forget version"
    }
  }

  /// SettingsScopeSentence.tsx hides the scope on device-only pages.
  var serverScoped: Bool { ![.appearance, .connections, .archive].contains(self) }
}

extension Notification.Name {
  /// The object, if any, is the `SettingsPage` to open.
  static let showSettings = Notification.Name("T3ShowSettings")
}

struct SettingsSidebar: View {
  @Binding var page: SettingsPage?
  @State private var query = ""
  @State private var hovered = false
  @FocusState private var searching: Bool
  @State private var slashMonitor: Any?
  @State private var windowAnchor = WindowAnchor()

  private var pages: [SettingsPage] {
    let needle = query.trimmingCharacters(in: .whitespaces).lowercased()
    guard !needle.isEmpty else { return SettingsPage.allCases }
    return SettingsPage.allCases.filter { "\($0.title) \($0.keywords)".localizedStandardContains(needle) }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 8) {
        Image(systemName: "magnifyingglass").font(.system(size: 13)).foregroundStyle(Theme.mutedForeground.opacity(0.8))
          .accessibilityHidden(true)
        TextField("", text: $query)
          .textFieldStyle(.plain)
          .accessibilityLabel("Search settings")
          .font(.system(size: 13, weight: .medium))
          .focused($searching)
          .overlay(alignment: .leading) {
            if query.isEmpty {
              Text("Search").font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.mutedForeground)
                .allowsHitTesting(false)
            }
          }
          .onSubmit { if let first = pages.first { open(first) } }
          .onExitCommand { query = "" }
        if query.isEmpty {
          Text("/").font(Theme.Text.xxs.monospaced()).foregroundStyle(Theme.mutedForeground)
            .padding(.horizontal, 5).frame(height: 18)
            .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(Theme.border) }
        } else {
          Button { query = "" } label: { Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)) }
            .buttonStyle(.plain).foregroundStyle(Theme.mutedForeground).help("Clear settings search")
            .accessibilityLabel("Clear settings search")
        }
      }
      .padding(.horizontal, 8)
      .frame(height: 32)
      .background(hovered ? Theme.sidebarRowHover : .clear, in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
      .onHover { hovered = $0 }
      ScrollView {
        VStack(spacing: 1) {
          if pages.isEmpty {
            Text("No settings found").font(Theme.Text.xs).foregroundStyle(Theme.mutedForeground).padding(.vertical, 24)
          }
          ForEach(pages) { item in
            SettingsNavRow(item: item, selected: item == page) { open(item) }
          }
        }
      }
      .scrollIndicators(.never)
      SettingsNavRow(title: "Back", icon: "arrow.left", selected: false) { page = nil }
    }
    .padding(8)
    .background(Theme.sidebar)
    .navigationSplitViewColumnWidth(min: 220, ideal: 280)
    .background(windowAnchor)
    .onAppear(perform: installSlashShortcut)
    .onDisappear {
      if let slashMonitor { NSEvent.removeMonitor(slashMonitor) }
      slashMonitor = nil
    }
  }

  private func open(_ item: SettingsPage) {
    page = item
    query = ""
  }

  /// "/" focuses search unless a text field already has focus (SettingsSidebarNav.tsx).
  private func installSlashShortcut() {
    guard slashMonitor == nil else { return }
    slashMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
      let modifiers = event.modifierFlags.intersection([.command, .control, .option])
      guard event.charactersIgnoringModifiers == "/", modifiers.isEmpty, let window = event.window,
        window === windowAnchor.window, !(window.firstResponder is NSText), window.attachedSheet == nil
      else { return event }
      searching = true
      return nil
    }
  }
}

private struct SettingsNavRow: View {
  let title: String
  let icon: String
  let selected: Bool
  let action: () -> Void
  @State private var hovered = false

  init(item: SettingsPage, selected: Bool, action: @escaping () -> Void) {
    self.init(title: item.title, icon: item.icon, selected: selected, action: action)
  }

  init(title: String, icon: String, selected: Bool, action: @escaping () -> Void) {
    self.title = title
    self.icon = icon
    self.selected = selected
    self.action = action
  }

  var body: some View {
    Button(action: action) {
      HStack(spacing: 8) {
        Image(systemName: icon).font(.system(size: 12)).frame(width: 16)
          .foregroundStyle(selected || hovered ? Theme.foreground : Theme.mutedForeground.opacity(0.6))
        Text(title).font(.system(size: 13, weight: selected ? .medium : .regular))
          .foregroundStyle(selected || hovered ? Theme.foreground : Theme.mutedForeground)
        Spacer(minLength: 0)
      }
      .padding(.horizontal, 8)
      .frame(height: 30)
      .background(
        selected ? Theme.sidebarRowSelected : hovered ? Theme.sidebarRowHover : .clear,
        in: RoundedRectangle(cornerRadius: Theme.radiusSmall)
      )
      .shadow(color: .black.opacity(selected ? 0.05 : 0), radius: 1, y: 0.5)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hovered = $0 }
  }
}

/// The content column: breadcrumb, scope sentence, then the page.
struct SettingsDetail: View {
  let state: AppState
  let page: SettingsPage
  let model: AppModel
  @Binding var environmentKey: String?
  @Binding var projectKey: String?
  let close: () -> Void

  var body: some View {
    Group {
      if page == .archive {
        ArchivedThreadsView(model: model, close: close)
      } else {
        ScrollView {
          VStack(alignment: .leading, spacing: 32) {
            if page.serverScoped {
              SettingsScopeSentence(
                state: state, model: model, environmentKey: $environmentKey, projectKey: $projectKey,
                showsProject: page == .providers && Self.supportsProjectOverrides(model))
            }
            content
          }
          .padding(.horizontal, 24)
          .padding(.top, 24)
          .padding(.bottom, 48)
          .frame(maxWidth: page == .providers ? 1024 : 896)
          .frame(maxWidth: .infinity)
        }
      }
    }
    .background(Theme.background)
    .navigationTitle("Settings")
    .toolbar(removing: .title)
    .toolbarBackground(Theme.background, for: .windowToolbar)
    .toolbarBackgroundVisibility(.visible, for: .windowToolbar)
    .toolbar {
      ToolbarItem(placement: .navigation) {
        HStack(spacing: 10) {
          Text("Settings").foregroundStyle(Theme.mutedForeground)
          Text("/").foregroundStyle(Theme.mutedForeground.opacity(0.6))
          Text(page.title).fontWeight(.medium).foregroundStyle(Theme.foreground)
        }
        .font(.system(size: 14))
        .padding(.horizontal, 8)
      }
      .sharedBackgroundHidden()
    }
    .task(id: model.key) { await model.followServerConfig() }
  }

  /// Older servers drop an unknown `providerInstances` override key, so the
  /// project axis only appears where the override can take effect.
  static func supportsProjectOverrides(_ model: AppModel) -> Bool {
    model.capabilities["projectProviderInstanceOverrides"]?.bool == true
  }

  @ViewBuilder private var content: some View {
    switch page {
    case .general: GeneralSettingsView(model: model)
    case .appearance: AppearanceSettingsView()
    case .projects: ProjectsSettingsView(model: model)
    case .keybindings: KeybindingsSettingsView(model: model)
    case .providers:
      ProvidersSettingsView(
        model: model,
        projectIds: Self.supportsProjectOverrides(model)
          ? model.sections.first { $0.id == projectKey }?.members.map(\.projectId) ?? [] : [])
    case .integrations: IntegrationsSettingsView(model: model)
    case .scheduledTasks: ScheduledTasksView(model: model)
    case .sourceControl: SourceControlSettingsView(model: model)
    case .storage: StorageSettingsView(model: model)
    case .connections: ConnectionsSettingsView(model: model)
    case .archive: EmptyView()
    case .usage: UsageSettingsView(model: model)
    case .diagnostics: DiagnosticsSettingsView(model: model)
    case .server:
      LocalServerSettingsView(backend: state.localBackend)
      ServerSettingsView(model: model, state: state)
    }
  }
}

/// "Applying settings for [project] on [environment]" (SettingsScopeSentence.tsx).
struct SettingsScopeSentence: View {
  let state: AppState
  let model: AppModel
  @Binding var environmentKey: String?
  @Binding var projectKey: String?
  let showsProject: Bool

  var body: some View {
    HStack(spacing: 6) {
      Text("Applying settings")
      if showsProject {
        Text("for")
        Menu {
          Picker("Project", selection: $projectKey) {
            Text("All projects").tag(String?.none)
            Divider()
            ForEach(model.sections) { Text($0.title).tag(Optional($0.id)) }
          }
          .pickerStyle(.inline)
        } label: {
          ScopeChip(icon: nil, label: model.sections.first { $0.id == projectKey }?.title ?? "All projects")
        }
        .scopeMenuStyle()
      }
      Text("on")
      Menu {
        Picker("Environment", selection: Binding(get: { model.key }, set: { environmentKey = $0 })) {
          ForEach(state.environments, id: \.key) { Text(state.label($0)).tag($0.key) }
        }
        .pickerStyle(.inline)
      } label: {
        ScopeChip(icon: model.serverIsLocal ? "laptopcomputer" : "desktopcomputer", label: state.label(model))
      }
      .scopeMenuStyle()
    }
    .font(Theme.Text.base)
    .foregroundStyle(Theme.mutedForeground)
    .padding(.horizontal, 16)
    .onChange(of: model.key) { projectKey = nil }
  }
}

private struct ScopeChip: View {
  let icon: String?
  let label: String
  @State private var hovered = false

  var body: some View {
    HStack(spacing: 5) {
      if let icon { Image(systemName: icon).font(.system(size: 12)) }
      Text(label).lineLimit(1)
      Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.mutedForeground)
    }
    .foregroundStyle(Theme.foreground)
    .padding(.horizontal, 6)
    .padding(.vertical, 2)
    .background(hovered ? Theme.accent : .clear, in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
    .onHover { hovered = $0 }
  }
}

extension View {
  fileprivate func scopeMenuStyle() -> some View {
    menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
  }
}

// MARK: - Layout primitives (settingsLayout.tsx, SettingsGroup.tsx)

/// A muted title above a rounded card whose rows are separated by hairlines.
struct SettingsSection<Header: View, Content: View>: View {
  let title: String
  @ViewBuilder let header: Header
  @ViewBuilder let content: Content

  init(_ title: String, @ViewBuilder header: () -> Header, @ViewBuilder content: () -> Content) {
    self.title = title
    self.header = header()
    self.content = content()
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 8) {
        Text(title).font(Theme.Text.sm).foregroundStyle(Theme.foreground.opacity(0.7))
        Spacer(minLength: 0)
        header
      }
      .frame(minHeight: 28)
      .padding(.horizontal, 16)
      SettingsCard { content }
    }
  }
}

extension SettingsSection where Header == EmptyView {
  init(_ title: String, @ViewBuilder content: () -> Content) {
    self.init(title, header: { EmptyView() }, content: content)
  }
}

struct SettingsCard<Content: View>: View {
  @ViewBuilder let content: Content

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      Group(subviews: content) { subviews in
        ForEach(subviews) { subview in
          if subview.id != subviews.first?.id { SettingsHairline() }
          subview
        }
      }
    }
    .settingsCardStyle()
  }
}

struct SettingsHairline: View {
  var body: some View { Rectangle().fill(Theme.border.opacity(0.5)).frame(height: 1) }
}

extension View {
  /// `rounded-xl border border-border/60 bg-card/40`.
  func settingsCardStyle() -> some View {
    background(Theme.card.opacity(0.4))
      .clipShape(RoundedRectangle(cornerRadius: Theme.radiusLarge))
      .overlay { RoundedRectangle(cornerRadius: Theme.radiusLarge).strokeBorder(Theme.border.opacity(0.6)) }
  }
}

/// Title and muted description on the left, the control on the right.
struct SettingsRow<Status: View, Control: View>: View {
  let title: String
  var description: String?
  /// The control sits under the text at full width, as the provider editor's fields do.
  var stacked = false
  @ViewBuilder let status: Status
  @ViewBuilder let control: Control

  init(
    _ title: String, description: String? = nil, stacked: Bool = false, @ViewBuilder status: () -> Status,
    @ViewBuilder control: () -> Control
  ) {
    self.title = title
    self.description = description
    self.stacked = stacked
    self.status = status()
    self.control = control()
  }

  var body: some View {
    let layout = stacked
      ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10)) : AnyLayout(HStackLayout(spacing: 32))
    layout {
      VStack(alignment: .leading, spacing: 4) {
        Text(title).font(Theme.Text.sm.weight(.medium)).foregroundStyle(Theme.foreground)
        if let description {
          Text(description).font(Theme.Text.xs).foregroundStyle(Theme.mutedForeground.opacity(0.8))
            .fixedSize(horizontal: false, vertical: true)
        }
        status.font(Theme.Text.xs).foregroundStyle(Theme.mutedForeground)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      HStack(spacing: 8) { control }.frame(maxWidth: stacked ? .infinity : nil, alignment: .leading)
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 12)
  }
}

extension SettingsRow where Status == EmptyView {
  init(_ title: String, description: String? = nil, stacked: Bool = false, @ViewBuilder control: () -> Control) {
    self.init(title, description: description, stacked: stacked, status: { EmptyView() }, control: control)
  }
}

extension SettingsRow where Status == EmptyView, Control == EmptyView {
  init(_ title: String, description: String? = nil) {
    self.init(title, description: description, status: { EmptyView() }, control: { EmptyView() })
  }
}

/// A switch row bound to a value.
struct SettingsToggleRow: View {
  let title: String
  var description: String?
  @Binding var isOn: Bool

  init(_ title: String, description: String? = nil, isOn: Binding<Bool>) {
    self.title = title
    self.description = description
    _isOn = isOn
  }

  var body: some View {
    SettingsRow(title, description: description) { SettingsSwitch(isOn: $isOn) }
  }
}

struct SettingsSwitch: View {
  @Binding var isOn: Bool

  var body: some View { Toggle("", isOn: $isOn).toggleStyle(.switch).labelsHidden().controlSize(.small).tint(Theme.primary) }
}

extension View {
  /// A compact menu picker for a settings row's control slot.
  func settingsPicker() -> some View { labelsHidden().pickerStyle(.menu).fixedSize() }
}

/// DraftInput: edits stay local until Return or the field loses focus, then
/// `commit` runs once with the new text.
struct SettingsTextField: View {
  let value: String
  var placeholder = ""
  var width: CGFloat? = 224
  var mono = false
  var secure = false
  var multiline = false
  let commit: (String) async -> Void
  @State private var draft: String?
  /// Return, then the blur that follows, would otherwise commit the same text twice.
  @State private var committing = false
  @FocusState private var focused: Bool

  var body: some View {
    let text = Binding(get: { draft ?? value }, set: { draft = $0 })
    Group {
      if secure {
        SecureField("", text: text, prompt: Text(placeholder))
      } else {
        TextField("", text: text, prompt: Text(placeholder), axis: multiline ? .vertical : .horizontal)
          .lineLimit(multiline ? 2...6 : 1...1)
      }
    }
    .textFieldStyle(.plain)
    .font(mono ? Theme.Text.mono : Theme.Text.sm)
    .focused($focused)
    .onSubmit(save)
    .onChange(of: focused) { _, now in if !now { save() } }
    // Leaving the page or closing the window keeps the edit, as blurring does.
    .onDisappear(perform: save)
    .padding(.horizontal, 10)
    .padding(.vertical, 6)
    .frame(width: width)
    .frame(maxWidth: width == nil ? .infinity : nil)
    .background(Theme.background, in: RoundedRectangle(cornerRadius: 8))
    .overlay {
      RoundedRectangle(cornerRadius: 8).strokeBorder(focused ? Theme.primary.opacity(0.6) : Theme.input, lineWidth: 1)
    }
  }

  private func save() {
    guard let draft, !committing else { return }
    guard draft != value else {
      self.draft = nil
      return
    }
    committing = true
    Task {
      await commit(draft)
      self.draft = nil
      committing = false
    }
  }
}

/// `actionError` from the last settings write.
struct SettingsErrorRow: View {
  let model: AppModel

  var body: some View {
    if let error = model.actionError {
      Text(error).foregroundStyle(Theme.error).font(Theme.Text.xs).textSelection(.enabled).padding(.horizontal, 16)
    }
  }
}
