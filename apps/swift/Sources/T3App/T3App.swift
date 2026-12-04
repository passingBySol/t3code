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
    let state = AppState()
    _state = State(initialValue: state)
    DesktopShell.shared.attach(state)
    // A SwiftPM executable starts as a background process without a Dock icon.
    NSApplication.shared.setActivationPolicy(.regular)
    NSApplication.shared.activate()
    AppearanceSettingsView.apply(UserDefaults.standard.string(forKey: "appearance") ?? "system")
    Debug.scheduleSnapshot()
    Debug.traceOcclusion()
    Debug.scheduleHide()
    Debug.scheduleZoom()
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
      CommandGroup(replacing: .newItem) {
        let model = state.current
        Button("New Thread") {
          if let project = model?.sections.first?.id { model?.startDraft(projectId: project) }
        }
        .shortcut("chat.new", (model?.keybindings ?? []), fallback: KeyboardShortcut("n", modifiers: .command))
        Button("Add Server…") { NotificationCenter.default.post(name: .addServer, object: nil) }
      }
      CommandGroup(before: .toolbar) {
        Button("Actual Size") { Zoom.shared.reset() }.keyboardShortcut("0", modifiers: .command)
        Button("Zoom In") { Zoom.shared.zoomIn() }.keyboardShortcut("=", modifiers: .command)
        Button("Zoom Out") { Zoom.shared.zoomOut() }.keyboardShortcut("-", modifiers: .command)
        Divider()
      }
      CommandMenu("Thread") {
        let model = state.current
        Button("Previous Thread") { state.openRelative(-1) }
          .shortcut("thread.previous", (model?.keybindings ?? []), fallback: KeyboardShortcut("[", modifiers: [.command, .shift]))
        Button("Next Thread") { state.openRelative(1) }
          .shortcut("thread.next", (model?.keybindings ?? []), fallback: KeyboardShortcut("]", modifiers: [.command, .shift]))
        Divider()
        Button("Stop") { Task { await model?.thread?.interrupt() } }
          .shortcut("thread.stop", (model?.keybindings ?? []), fallback: KeyboardShortcut(".", modifiers: .command))
          .disabled(model?.thread?.running != true)
        Button("Settle") {
          if let model, let id = model.selectedThreadId { Task { await model.perform(.settle, threadId: id) } }
        }
        .shortcut("thread.settle", (model?.keybindings ?? []), fallback: nil)
        Button("Pin") {
          if let model, let id = model.selectedThreadId { Task { await model.perform(.pin, threadId: id) } }
        }
        .shortcut("thread.pin", (model?.keybindings ?? []), fallback: nil)
        Divider()
        ForEach(1...9, id: \.self) { index in
          Button("Jump to Thread \(index)") {
            let rows = state.orderedThreads
            if index <= rows.count { state.open(rows[index - 1]) }
          }
          .shortcut("thread.jump.\(index)", (model?.keybindings ?? []), fallback: nil)
        }
      }
    }
    T3ConnectWindow(state: state)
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

  var body: some View {
    if state.environments.isEmpty {
      VStack(alignment: .leading, spacing: 0) {
        PairingView(state: state)
        T3ConnectView(state: state).padding(.horizontal, 32).frame(maxWidth: 520)
      }
    } else if let model = state.current {
      let settingsModel = settingsEnvironment.flatMap(state.environment) ?? model
      NavigationSplitView {
        if settingsPage != nil {
          SettingsSidebar(page: $settingsPage)
        } else {
          ServersSidebar(state: state, addServer: { addingServer = true })
        }
      } detail: {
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
      .environment(\.rpcConnection, model.viewConnection)
      .environment(\.keybindings, model.keybindings)
      .sheet(isPresented: $showingPalette) {
        CommandPaletteView(model: model) { showingPalette = false }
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
        Button("") { showingPalette = true }
          .shortcut("commandPalette.toggle", model.keybindings, fallback: KeyboardShortcut("k", modifiers: .command)).hidden()
        // ⌘+ (⇧⌘=) also zooms in, as in the Electron menu's hidden accelerator.
        Button("") { Zoom.shared.zoomIn() }.keyboardShortcut("+", modifiers: .command).hidden()
      }
      // Text without an explicit font follows the zoom too.
      .font(Theme.Text.sm)
      .overlay(alignment: .bottom) {
        if let error = model.actionError {
          Text(error).font(.caption).foregroundStyle(.red).padding(8)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6)).padding()
            .onTapGesture { model.actionError = nil }
        }
      }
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
  let close: () -> Void
  @State private var query = ""
  @State private var serverMatches: [AppModel.SearchMatch] = []

  private var titleMatches: [(id: String, title: String, project: String)] {
    let needle = query.trimmingCharacters(in: .whitespaces).lowercased()
    let all = model.threadTitles
    guard !needle.isEmpty else { return Array(all.prefix(8)) }
    return Array(all.filter { $0.title.lowercased().contains(needle) }.prefix(12))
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
    return needle.isEmpty ? list : list.filter { $0.0.lowercased().contains(needle) }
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

private struct KeybindingsKey: EnvironmentKey {
  static let defaultValue: [Keybinding] = []
}

private struct RpcConnectionKey: EnvironmentKey {
  static let defaultValue: RpcConnection? = nil
}

extension EnvironmentValues {
  var keybindings: [Keybinding] {
    get { self[KeybindingsKey.self] }
    set { self[KeybindingsKey.self] = newValue }
  }

  var rpcConnection: RpcConnection? {
    get { self[RpcConnectionKey.self] }
    set { self[RpcConnectionKey.self] = newValue }
  }
}

struct GeneralSettingsView: View {
  let model: AppModel
  @State private var workingShelf = ClientSettings.workingShelf
  @State private var notifications = ClientSettings.notifications
  @State private var grouping = ClientSettings.projectGrouping

  var body: some View {
    SettingsSection("This app") {
      SettingsRow("Projects in the sidebar", description: "How projects from the same repository are grouped.") {
        Picker("Projects in the sidebar", selection: $grouping) {
          Text("Group by repository").tag("repository")
          Text("Group by repository path").tag("repository_path")
          Text("Keep separate").tag("separate")
        }
        .settingsPicker()
        .onChange(of: grouping) { _, value in
          ClientSettings.projectGrouping = value
          model.refreshSidebar()
        }
      }
      SettingsToggleRow("Working shelf", description: "Group threads an agent is working on into a Working shelf.", isOn: $workingShelf)
        .onChange(of: workingShelf) { _, value in
          ClientSettings.workingShelf = value
          model.refreshSidebar()
        }
      SettingsToggleRow("Notifications", description: "Notify when a thread completes or needs you.", isOn: $notifications)
        .onChange(of: notifications) { _, value in ClientSettings.notifications = value }
    }
    DesktopShellSettingsSections()
    GeneralServerSettingsSections(model: model)
    SettingsErrorRow(model: model)
  }
}
