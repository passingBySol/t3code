import AppKit
import SwiftUI
import T3Core
import T3Net
import UniformTypeIdentifiers



@main
struct T3App: App {
  @State private var state = AppState()

  init() {
    // A SwiftPM executable starts as a background process without a Dock icon.
    NSApplication.shared.setActivationPolicy(.regular)
    NSApplication.shared.activate()
    AppearanceSettingsView.apply(UserDefaults.standard.string(forKey: "appearance") ?? "system")
    Debug.scheduleSnapshot()
    Debug.traceOcclusion()
    Debug.scheduleHide()
  }

  var body: some Scene {
    WindowGroup("T3 Code") {
      RootView(state: state)
        .frame(minWidth: 820, minHeight: 520)
    }
    .defaultSize(width: 1100, height: 780)
    .commands {
      CommandGroup(replacing: .newItem) {
        let model = state.current
        Button("New Thread") {
          if let project = model?.sections.first?.id { model?.startDraft(projectId: project) }
        }
        .shortcut("chat.new", (model?.keybindings ?? []), fallback: KeyboardShortcut("n", modifiers: .command))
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
    Settings {
      if let model = state.current {
        SettingsView(model: model, state: state)
      } else {
        Text("Connect to a server first.").padding(40)
      }
    }
  }
}

struct RootView: View {
  let state: AppState
  @State private var showingPalette = false
  @State private var addingServer = false

  var body: some View {
    if state.environments.isEmpty {
      PairingView(state: state)
    } else if let model = state.current {
      NavigationSplitView {
        ServersSidebar(state: state, addServer: { addingServer = true })
      } detail: {
        if let thread = model.thread {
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
      .sheet(isPresented: $addingServer) {
        PairingView(state: state) { addingServer = false }
      }
      .background {
        Button("") { showingPalette = true }
          .shortcut("commandPalette.toggle", model.keybindings, fallback: KeyboardShortcut("k", modifiers: .command)).hidden()
      }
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

struct SettingsView: View {
  let model: AppModel
  let state: AppState

  var body: some View {
    TabView {
      GeneralSettingsView(model: model).tabItem { Label("General", systemImage: "gearshape") }
      AppearanceSettingsView().tabItem { Label("Appearance", systemImage: "paintpalette") }
      ProvidersSettingsView(model: model).tabItem { Label("Providers", systemImage: "cpu") }
      SourceControlSettingsView(model: model).tabItem { Label("Source control", systemImage: "arrow.triangle.branch") }
      ProjectsSettingsView(model: model).tabItem { Label("Projects", systemImage: "folder") }
      IntegrationsSettingsView(model: model).tabItem { Label("Integrations", systemImage: "puzzlepiece.extension") }
      UsageSettingsView(model: model).tabItem { Label("Usage", systemImage: "chart.bar") }
      ScheduledTasksView(model: model).tabItem { Label("Scheduled", systemImage: "clock.arrow.circlepath") }
      KeybindingsSettingsView(model: model).tabItem { Label("Keybindings", systemImage: "keyboard") }
      ConnectionsSettingsView(model: model).tabItem { Label("Connections", systemImage: "iphone.and.arrow.forward") }
      StorageSettingsView(model: model).tabItem { Label("Storage", systemImage: "internaldrive") }
      DiagnosticsSettingsView(model: model).tabItem { Label("Diagnostics", systemImage: "stethoscope") }
      ServerSettingsView(model: model, state: state).tabItem { Label("Server", systemImage: "server.rack") }
    }
    .frame(width: 1040, height: 620)
    .task { await model.reloadConfig() }
  }
}

struct ProvidersSettingsView: View {
  let model: AppModel
  @State private var paths: [String: String] = [:]

  var body: some View {
    List {
      ForEach(model.config["providers"]?.array ?? [], id: \.self) { provider in
        let id = provider["instanceId"]?.string ?? ""
        let driver = provider["driver"]?.string ?? id
        let enabled = provider["enabled"]?.bool ?? false
        VStack(alignment: .leading, spacing: 6) {
          HStack {
            Toggle(
              isOn: Binding(
                get: { enabled },
                set: { value in Task { await model.updateProvider(id, driver: driver, enabled: value) } })
            ) {
              Text(provider["displayName"]?.string ?? id).font(.headline)
            }
            .toggleStyle(.switch)
            Spacer()
            Text(Self.statusLabel(provider)).font(.caption)
              .padding(.horizontal, 6).padding(.vertical, 2)
              .background(Self.statusColor(provider).opacity(0.18), in: Capsule())
            Button { Task { await model.refreshProvider(id) } } label: { Image(systemName: "arrow.clockwise") }
              .buttonStyle(.borderless)
              .help("Check again")
          }
          Text(Self.details(provider)).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
          ProviderModelsDisclosure(model: model, instanceId: id, driver: driver)
          if let message = provider["message"]?.string {
            Text(message).font(.caption).foregroundStyle(.red).textSelection(.enabled)
          }
          HStack {
            TextField(
              "Binary path (default: \(driver))",
              text: Binding(
                get: { paths[id] ?? model.serverSettings["providerInstances"]?[id]?["config"]?["binaryPath"]?.string ?? "" },
                set: { paths[id] = $0 }))
            .textFieldStyle(.roundedBorder)
            .font(.caption.monospaced())
            if let edited = paths[id] {
              Button("Save") {
                Task {
                  await model.updateProvider(id, driver: driver, binaryPath: .some(edited))
                  paths[id] = nil
                }
              }
            }
          }
          .controlSize(.small)
        }
        .padding(.vertical, 4)
      }
    }
  }

  static func statusLabel(_ provider: JSON) -> String {
    if provider["enabled"]?.bool == false { return "Disabled" }
    if provider["installed"]?.bool == false { return "Not installed" }
    switch provider["status"]?.string {
    case "ready": return provider["auth"]?["status"]?.string == "unauthenticated" ? "Signed out" : "Ready"
    case let status?: return status.capitalized
    default: return "Unknown"
    }
  }

  static func statusColor(_ provider: JSON) -> Color {
    switch statusLabel(provider) {
    case "Ready": .green
    case "Disabled", "Unknown": .gray
    default: .orange
    }
  }

  static func details(_ provider: JSON) -> String {
    [
      provider["driver"]?.string,
      provider["version"]?.string.map { "v\($0)" },
      provider["auth"]?["label"]?.string ?? provider["auth"]?["email"]?.string,
      (provider["models"]?.array?.count).map { "\($0) models" },
    ]
    .compactMap { $0 }
    .joined(separator: " · ")
  }
}

struct ServerSettingsView: View {
  let model: AppModel
  let state: AppState
  @State private var confirmingForget = false

  var body: some View {
    Form {
      LabeledContent("Server", value: model.config["environment"]?["label"]?.string ?? "—")
      LabeledContent("Version", value: model.config["environment"]?["serverVersion"]?.string ?? "—")
      LabeledContent("Working directory", value: model.config["cwd"]?.string ?? "—")
      LabeledContent("Connection") {
        switch model.phase {
        case .live: Text("Connected").foregroundStyle(.green)
        case .connecting: Text("Connecting…")
        case .needsPairing: Text("Not paired")
        case .failed(let message): Text(message).foregroundStyle(.red)
        }
      }
      Button("Forget this server…", role: .destructive) { confirmingForget = true }
    }
    .formStyle(.grouped)
    .confirmationDialog("Forget this server?", isPresented: $confirmingForget) {
      Button("Forget", role: .destructive) { state.remove(model) }
    } message: {
      Text("The saved credential is removed. You will need a new pairing link to reconnect.")
    }
  }
}

/// ⌘K: jump to a thread by title or content, or run an action.
struct CommandPaletteView: View {
  let model: AppModel
  let close: () -> Void
  @State private var query = ""
  @State private var serverMatches: [AppModel.SearchMatch] = []
  @Environment(\.openSettings) private var openSettings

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
    list.append(("Pull requests…", { NotificationCenter.default.post(name: .showPullRequests, object: nil) }))
    list.append(("Settings…", { openSettings() }))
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
    Form {
      Picker("Projects in the sidebar", selection: $grouping) {
        Text("Group by repository").tag("repository")
        Text("Group by repository path").tag("repository_path")
        Text("Keep separate").tag("separate")
      }
      .onChange(of: grouping) { _, value in
        ClientSettings.projectGrouping = value
        model.refreshSidebar()
      }
      Toggle("Group threads an agent is working on into a Working shelf", isOn: $workingShelf)
        .onChange(of: workingShelf) { _, value in
          ClientSettings.workingShelf = value
          model.refreshSidebar()
        }
      Toggle("Notify when a thread completes or needs you", isOn: $notifications)
        .onChange(of: notifications) { _, value in ClientSettings.notifications = value }
      GeneralServerSettingsSections(model: model)
      SettingsErrorRow(model: model)
    }
    .formStyle(.grouped)
  }
}
