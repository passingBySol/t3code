import AppKit
import SwiftUI
import T3Core
import T3Net
import UniformTypeIdentifiers

/// Every environment's projects in one list; the bottom bar acts on the
/// selected environment.
struct ServersSidebar: View {
  let state: AppState
  let addServer: () -> Void

  var body: some View {
    List(selection: Binding(get: { state.selectionTag }, set: { state.select(tag: $0) })) {
      if state.environments.count > 1 {
        Section("Servers") {
          ForEach(state.environments, id: \.key) { environment in
            HStack(spacing: 6) {
              Image(systemName: "server.rack")
              Text(state.label(environment)).fontWeight(environment.key == state.current?.key ? .semibold : .regular)
              Spacer()
              switch environment.phase {
              case .live: Circle().fill(.green).frame(width: 6, height: 6)
              case .failed: Circle().fill(.red).frame(width: 6, height: 6)
              default: ProgressView().controlSize(.mini)
              }
            }
            .font(.caption)
            .contentShape(Rectangle())
            .onTapGesture { state.selectedKey = environment.key }
            .help("New projects and the footer act on the selected server")
            .contextMenu {
              Button("Remove server", role: .destructive) { state.remove(environment) }
            }
          }
        }
      }
      SidebarView(state: state)
    }
    .listStyle(.sidebar)
    .navigationSplitViewColumnWidth(min: 220, ideal: 280)
    .safeAreaInset(edge: .bottom) {
      if let model = state.current { SidebarFooter(model: model, addServer: addServer) }
    }
  }
}

struct PairingView: View {
  let state: AppState
  var done: (() -> Void)?
  @State private var link = ""

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Connect to a T3 Code server").font(.title2.bold())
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
    }
    .padding(32)
    .frame(maxWidth: 520)
  }

  private func connect() {
    Task {
      await state.pair(link)
      if state.pairingError == nil { done?() }
    }
  }
}

enum Shelf { case pinned, active, snoozed, settled }

/// Every environment's projects, grouped across environments; each action goes
/// to the environment that owns the row or project.
struct SidebarView: View {
  let state: AppState
  @State private var expandedSettled: Set<String> = []
  @State private var renaming: ThreadRow?
  @State private var renameText = ""
  @State private var deleting: ThreadRow?
  @State private var showingArchived = false
  @State private var showingPullRequests = false
  @State private var addingProject = false
  @State private var projectPath = ""
  @State private var renamingProject: ProjectSection?
  @State private var projectTitle = ""
  @State private var removingProject: ProjectSection?

  var body: some View {
    Group {
      ForEach(state.sidebar) { section in
        let owner = state.environment(section.representative.environment)
        Section {
          ForEach(section.pinned) { row($0, .pinned) }
            .onMove { from, to in move(section.pinned, from: from, to: to, section: section, pinned: true) }
          if !section.working.isEmpty {
            Text("Working").font(.caption).foregroundStyle(.secondary)
            ForEach(section.working) { row($0, .active) }
          }
          ForEach(section.active) { row($0, .active) }
            .onMove(perform: owner?.canReorderActive == true
              ? { from, to in move(section.active, from: from, to: to, section: section, pinned: false) } : nil)
          if section.pinned.isEmpty, section.active.isEmpty, section.working.isEmpty {
            Text("No active threads").font(.callout).foregroundStyle(.tertiary)
          }
          ForEach(section.snoozed) { row($0, .snoozed) }
          if !section.settled.isEmpty {
            let expanded = expandedSettled.contains(section.id)
            Button(expanded ? "Settled" : "Settled (\(section.settled.count))") {
              if expanded { expandedSettled.remove(section.id) } else { expandedSettled.insert(section.id) }
            }
            .buttonStyle(.plain)
            .font(.callout)
            .foregroundStyle(.secondary)
            if expanded {
              ForEach(section.settled) { row($0, .settled) }
            }
          }
        } header: {
          HStack {
            Text(section.title)
            if !section.otherEnvironments.isEmpty {
              Image(systemName: "server.rack").help("Also on \(section.otherEnvironments.joined(separator: ", "))")
            }
            Spacer()
            Button { owner?.startDraft(projectId: section.representative.projectId) } label: {
              Image(systemName: "square.and.pencil")
            }
            .buttonStyle(.borderless)
            .help("New thread in \(section.title)")
          }
          .contextMenu {
            Button("New thread") { owner?.startDraft(projectId: section.representative.projectId) }
            Button("Rename project…") {
              projectTitle = section.title
              renamingProject = section
            }
            Button("Remove project…", role: .destructive) { removingProject = section }
          }
        }
      }
    }
    .alert("Add project", isPresented: $addingProject) {
      TextField("Folder path on the server", text: $projectPath)
      Button("Add") { Task { await state.current?.addProject(path: projectPath, title: nil) } }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("The server is on another machine, so enter the folder's path there.")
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
    .onReceive(NotificationCenter.default.publisher(for: .showArchived)) { _ in showingArchived = true }
    .onReceive(NotificationCenter.default.publisher(for: .showPullRequests)) { _ in showingPullRequests = true }
    .onReceive(NotificationCenter.default.publisher(for: .addProject)) { note in
      if let model = (note.object as? String).flatMap(state.environment) { addProject(model) }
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
  }

  private func row(_ thread: ThreadRow, _ shelf: Shelf) -> some View {
    ThreadRowView(thread: thread, icon: shelf == .pinned ? "pin.fill" : shelf == .snoozed ? "moon.zzz" : nil)
      .tag(thread.id)
      .contextMenu {
        Button("Rename…") {
          renameText = thread.title
          renaming = thread
        }
        Divider()
        if shelf == .pinned {
          action("Unpin", .unpin, thread)
        } else {
          action("Pin", .pin, thread)
        }
        if shelf == .settled {
          action("Unsettle", .unsettle, thread)
        } else {
          action("Settle", .settle, thread)
        }
        if shelf == .snoozed {
          action("Unsnooze", .unsnooze, thread)
        } else {
          Menu("Snooze") {
            action("1 hour", .snooze(until: Date().addingTimeInterval(3600)), thread)
            action("3 hours", .snooze(until: Date().addingTimeInterval(3 * 3600)), thread)
            action("Tomorrow morning", .snooze(until: Self.tomorrowMorning()), thread)
          }
        }
        Divider()
        action("Archive", .archive, thread)
        Button("Delete…", role: .destructive) { deleting = thread }
      }
  }

  private func action(_ title: String, _ action: ThreadAction, _ thread: ThreadRow) -> some View {
    Button(title) { Task { await state.environment(thread.environment)?.perform(action, threadId: thread.threadId) } }
  }

  /// A local server can use this Mac's folder picker; a remote one needs its own path.
  private func addProject(_ model: AppModel) {
    guard model.serverIsLocal else {
      projectPath = ""
      addingProject = true
      return
    }
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.prompt = "Add Project"
    if panel.runModal() == .OK, let url = panel.url {
      Task { await model.addProject(path: url.path, title: nil) }
    }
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

struct SidebarFooter: View {
  let model: AppModel
  let addServer: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      if case .failed(let message) = model.phase {
        Text(message).font(.caption).foregroundStyle(.red)
      }
      HStack {
        Button { NotificationCenter.default.post(name: .showArchived, object: nil) } label: {
          Label("Archived", systemImage: "archivebox")
        }
        Button { NotificationCenter.default.post(name: .showPullRequests, object: nil) } label: {
          Label("Pull requests", systemImage: "arrow.triangle.pull")
        }
        Spacer()
        Button { NotificationCenter.default.post(name: .addProject, object: model.key) } label: {
          Image(systemName: "folder.badge.plus")
        }
        .help("Add project")
        Button(action: addServer) { Image(systemName: "server.rack") }.help("Add another server")
      }
      .buttonStyle(.borderless)
    }
    .padding(8)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(.bar)
  }
}

struct ThreadRowView: View {
  let thread: ThreadRow
  var icon: String?

  var body: some View {
    HStack(spacing: 6) {
      if let icon { Image(systemName: icon).font(.caption2).foregroundStyle(.secondary) }
      Text(thread.title).lineLimit(1).fontWeight(thread.unread ? .semibold : .regular)
      Spacer(minLength: 0)
      if thread.subagents > 0 {
        Label("\(thread.subagents)", systemImage: "arrow.triangle.branch").font(.caption2)
          .foregroundStyle(.purple).labelStyle(.titleAndIcon).help("\(thread.subagents) subagents")
      }
      if let color = Self.color(thread) {
        Circle().fill(color).frame(width: 7, height: 7).help(Self.label(thread))
      }
    }
  }

  /// Static dots only: continuously repainting indicators cost GPU all day.
  static func color(_ thread: ThreadRow) -> Color? {
    switch thread.status {
    case "working": .blue
    case "approval", "input": .orange
    case "failed": .red
    case "limited": .purple
    case "waiting": .gray
    default: thread.unread ? .accentColor : nil
    }
  }

  static func label(_ thread: ThreadRow) -> String {
    switch thread.status {
    case "working": "Working"
    case "approval": "Needs approval"
    case "input": "Needs your answer"
    case "failed": "Failed"
    case "limited": "Usage limit reached"
    case "waiting": "Waiting"
    default: "Finished — not viewed yet"
    }
  }
}
