import AppKit
import Foundation
import Observation
import T3Core
import T3Net

/// One transcript row, flattened from a `visibleTurnItems` entry so SwiftUI
/// diffs cheap value types instead of the whole JSON item.
struct TranscriptRow: Identifiable, Equatable {
  enum Kind: Equatable { case user, assistant, reasoning, tool, notice, error, subagent, plan, todo, divider, page }
  var id: String
  let kind: Kind
  let title: String
  let body: String
  let streaming: Bool
  /// Set on checkpoint rows: opens that turn's diff and offers restore.
  let checkpointId: String?
  /// Set on command rows whose output can be streamed (`subscribeCommandOutput`).
  let hasOutput: Bool
  /// Subagent rows: the child thread to open. Plan rows: the plan id. Assistant
  /// rows: the run they finished, for "fork from here".
  let childThreadId: String?
  /// Images and files on user messages: (id, name, mimeType).
  let attachments: [AttachmentRef]
  /// Find results point at messages; their rows carry the message id.
  let messageId: String?
  let planId: String?
  let runId: String?
  /// The thread that ran `runId`: a fork's copied history keeps its source's.
  let sourceThreadId: String?
  let completed: Bool
  /// ISO timestamps, for the "Worked for" duration of a folded turn.
  var startedAt: String?
  let endedAt: String?
  /// User rows: `turn_start`, `queued_turn`, `steer`, `promoted_queued_to_steer`.
  let inputIntent: String?
  /// User rows written by another agent (userMessage.ts `attribution == "agent"`), and its thread.
  let sentByAgent: Bool
  let senderThreadId: String?
  /// Divider rows: red, as "Run interrupted" is; and the thread their action opens.
  let danger: Bool
  let linkedThreadId: String?
  /// Handoff rows: the model selections on each side.
  let handoff: (from: [JSON], to: JSON)?
  /// Subagent rows: the agent's state, live from `projection.subagents` once grouped.
  var agent: Agent?
  /// Page rows: the page an agent published with `html_render`.
  var page: HtmlPage?
  /// A subagent group's agents, this row first (`grouped(_:agents:activeRunId:)`).
  var members: [TranscriptRow] = []
  /// Changes whenever the source item does. SwiftUI diffs rows on every
  /// publish; comparing a streaming message's full text each time would cost
  /// O(length) per row per frame.
  var revision: Int

  static func == (left: TranscriptRow, right: TranscriptRow) -> Bool {
    left.id == right.id && left.revision == right.revision && left.kind == right.kind
      && left.title == right.title && left.streaming == right.streaming && left.agent == right.agent
      && left.members == right.members
  }

  init(item: JSON) {
    id = item.id ?? UUID().uuidString
    streaming = item["streaming"]?.bool == true
    checkpointId = item["type"]?.string == "checkpoint" ? item["checkpointId"]?.string : nil
    hasOutput = item["type"]?.string == "command_execution"
    childThreadId = item["childThreadId"]?.string
    messageId = item["messageId"]?.string
    attachments = (item["attachments"]?.array ?? []).compactMap { attachment in
      guard let id = attachment.id else { return nil }
      return AttachmentRef(
        id: id, name: attachment["name"]?.string ?? "attachment",
        mimeType: attachment["mimeType"]?.string ?? "", isImage: attachment["type"]?.string == "image")
    }
    planId = item["planId"]?.string
    // A handoff is a standing divider on the web, so it stays out of its run's "Worked for" fold.
    runId = item["type"]?.string == "handoff" ? nil : item["runId"]?.string
    sourceThreadId = item["threadId"]?.string
    completed = item["status"]?.string == "completed"
    startedAt = item["startedAt"]?.string ?? item["createdAt"]?.string
    endedAt = item["completedAt"]?.string ?? item["updatedAt"]?.string
    inputIntent = item["inputIntent"]?.string
    sentByAgent = item["createdBy"]?.string == "agent" && item["creationSource"]?.string != "server"
      && item["scheduledTaskId"] == nil
    senderThreadId = item["senderThreadId"]?.string
    let lifecycle = TranscriptRow.lifecycle(item)
    danger = lifecycle?.danger ?? false
    linkedThreadId = lifecycle?.threadId
    handoff = item["type"]?.string == "handoff" ? TranscriptRow.handoffEndpoints(item) : nil
    agent = item["type"]?.string == "subagent" ? Agent(item) : nil
    var hasher = Hasher()
    hasher.combine(item["updatedAt"]?.string)
    hasher.combine(item["status"]?.string)
    hasher.combine(item["text"]?.string?.utf8.count)
    hasher.combine(item["completedAt"]?.string)
    revision = hasher.finalize()
    let type = item["type"]?.string ?? ""
    let text = item["text"]?.string ?? ""
    switch type {
    case "user_message":
      (kind, title, body) = (.user, "You", text)
    case "assistant_message":
      (kind, title, body) = (.assistant, "Assistant", TranscriptRow.withoutToolsPreamble(text))
    case "reasoning":
      (kind, title, body) = (.reasoning, "Thinking", text)
    case "command_execution":
      let command = item["input"]?.string ?? item["title"]?.string ?? "Command"
      let exit = item["exitCode"]?.number.map { " → exit \(JSON.format($0))" } ?? ""
      (kind, title, body) = (.tool, "$ \(command)\(exit)", "")
    case "dynamic_tool":
      page = HtmlPage(item: item)
      (kind, title, body) = (page == nil ? .tool : .page, item["title"]?.string ?? item["toolName"]?.string ?? "Tool", "")
    case "file_change":
      (kind, title, body) = (.tool, TranscriptRow.fileChangeTitle(item), "")
    case "approval_request":
      let detail = item["prompt"]?.string ?? item["requestKind"]?.string ?? ""
      (kind, title, body) = (.tool, TranscriptRow.approvalTitle(item), detail)
    case "user_input_request":
      let answered = !(item["questionAnswer"] ?? .null).isNull
      (kind, title, body) = (.tool, item["title"]?.string ?? (answered ? "Answered questions" : "Input requested"), "")
    case "web_search":
      let patterns = item["patterns"]?.array?.compactMap(\.string).joined(separator: ", ") ?? ""
      (kind, title, body) = (.tool, "Searched \(patterns)", "")
    case "checkpoint":
      let files = item["files"]?.array?.count ?? 0
      (kind, title, body) = (.notice, "\(files) file\(files == 1 ? "" : "s") changed", "")
    case "error":
      let message = item["failure"]?["message"]?.string ?? "Error"
      (kind, title, body) = (.error, "Error", message)
    case "subagent":
      let progress = item["result"]?.string ?? item["progress"]?.string ?? ""
      let heading = item["title"]?.string ?? item["prompt"]?.string ?? "Subagent"
      (kind, title, body) = (.subagent, heading, TranscriptRow.previewText(progress))
    case "proposed_plan":
      (kind, title, body) = (.plan, "Proposed plan", item["markdown"]?.string ?? "")
    case "handoff":
      // The body keeps raw ids for find and copy; the divider shows display names.
      let from = (item["fromModelSelections"]?.array ?? []).compactMap { $0["model"]?.string ?? $0["instanceId"]?.string }
      let sources = from.isEmpty ? (item["fromProviderInstanceIds"]?.array ?? []).compactMap(\.string) : from
      let target = item["toModel"]?.string ?? item["toProviderInstanceId"]?.string ?? ""
      (kind, title, body) = (.divider, "Context handoff", sources.isEmpty ? target : "\(sources.joined(separator: ", ")) → \(target)")
    case "todo_list":
      let steps = item["steps"]?.array?.map { step in
        let mark = step["status"]?.string == "completed" ? "☑" : step["status"]?.string == "running" ? "◐" : "☐"
        return "\(mark) \(step["text"]?.string ?? "")"
      }
      (kind, title, body) = (.todo, item["explanation"]?.string ?? "To-do", steps?.joined(separator: "\n") ?? "")
    default:
      if let lifecycle {
        (kind, title, body) = (.divider, lifecycle.label, lifecycle.detail)
        break
      }
      let message = item["message"]?.string ?? item["summary"]?.string ?? item["title"]?.string ?? ""
      (kind, title, body) = (.notice, type.replacingOccurrences(of: "_", with: " "), message)
    }
  }
}

/// One project's sidebar shelves (T3Core `Sidebar.shelves`), as cheap rows.
struct AttachmentRef: Identifiable, Equatable {
  let id: String
  let name: String
  let mimeType: String
  let isImage: Bool
}

struct ProjectSection: Identifiable, Equatable {
  let id: String
  let title: String
  /// Where new threads, renames and removals go when the section groups several projects.
  var representative = ProjectRef(environment: "", projectId: "")
  var members: [ProjectRef] = []
  /// Servers besides the selected one that this section's projects live on.
  var otherEnvironments: [String] = []
  let pinned: [ThreadRow]
  var working: [ThreadRow] = []
  let active: [ThreadRow]
  let snoozed: [ThreadRow]
  let settled: [ThreadRow]

  var threadCount: Int { pinned.count + working.count + active.count + snoozed.count + settled.count }
  /// Threads not snoozed or settled: what the project's count and smart lists show.
  var open: [ThreadRow] { pinned + working + active }
  var everyThread: [ThreadRow] { open + snoozed + settled }
}

extension ProjectSection {
  /// Threads with no environment of their own (one-environment shelves) belong to `environment`.
  init(
    _ shelves: ProjectShelves, environment: String, subagents: (_ environment: String) -> [String: Int],
    otherEnvironments: [String] = []
  ) {
    let row = { (thread: SidebarThread) in
      let key = thread.environment.isEmpty ? environment : thread.environment
      return ThreadRow(thread.json, environment: key, subagents: subagents(key)[thread.id ?? ""] ?? 0)
    }
    let scope = { (ref: ProjectRef) in
      ref.environment.isEmpty ? ProjectRef(environment: environment, projectId: ref.projectId) : ref
    }
    self.init(
      id: shelves.projectId, title: shelves.title, representative: scope(shelves.representative),
      members: shelves.members.map(scope), otherEnvironments: otherEnvironments, pinned: shelves.pinned.map(row),
      working: shelves.working.map(row), active: shelves.active.map(row), snoozed: shelves.snoozed.map(row),
      settled: shelves.settled.map(row))
  }
}

struct ThreadRow: Identifiable, Equatable {
  /// "<environment>|<thread>", the sidebar selection tag.
  let id: String
  let threadId: String
  let environment: String
  let title: String
  /// Sidebar.logic.ts `resolveSidebarThreadStatus`: approval, input, waiting,
  /// working, failed, limited or ready.
  let status: String
  let unread: Bool
  var subagents = 0
  /// Milliseconds behind the row's relative time: last send, and when it settled.
  let activityAt: Double?
  let settledAt: Double?
  let pullRequest: PullRequestBadge?
  let projectId: String?
  let branch: String?
  let worktreePath: String?
  /// For "Fork to": a thread without a run has nothing to carry over.
  let hasRun: Bool
  let modelSelection: JSON
  /// The shell's `latestVisibleMessage`: the latest finished agent message, cut short by the server.
  let preview: String?

  var needsAttention: Bool { status == "approval" || status == "input" }
  var running: Bool { status == "working" }

  init(_ thread: JSON, environment: String, subagents: Int = 0) {
    self.subagents = subagents
    self.environment = environment
    threadId = thread.id ?? ""
    id = "\(environment)|\(threadId)"
    title = thread["title"]?.string ?? "Untitled"
    status = Sidebar.status(thread)
    unread = Sidebar.isUnread(thread)
    activityAt = RowTime.activity(thread)
    settledAt = RowTime.settled(thread)
    pullRequest = PullRequestBadge(thread)
    projectId = thread["projectId"]?.string
    branch = thread["branch"]?.string
    worktreePath = thread["worktreePath"]?.string
    hasRun = thread["latestRunId"].map { !$0.isNull } ?? false
    modelSelection = thread["modelSelection"] ?? .null
    preview = thread["latestVisibleMessage"]?["text"]?.string.map(Self.plain)
  }

  /// A preview reads as prose: link text without its URL, no emphasis or code marks.
  static func plain(_ markdown: String) -> String {
    markdown
      .replacing(#/\[([^\]]*)\]\([^)]*\)?/#) { String($0.output.1) }
      .replacing(#/\*\*|__|`|^#+ /#, with: "")
  }
}

enum ConnectionPhase: Equatable {
  case needsPairing
  case connecting
  case live
  case failed(String)
}

@MainActor @Observable
final class AppModel {
  var phase: ConnectionPhase = .connecting
  var sections: [ProjectSection] = []
  var selectedThreadId: String?
  private(set) var thread: ThreadModel?
  var providers: [ProviderOption] = [] {
    didSet { if providers != oldValue { refreshDraftModel() } }
  }
  /// Raw `server.getConfig` and `server.getSettings`, for the Settings window.
  var config: JSON = .null {
    didSet { keybindings = Keybinding.from(config) }
  }
  var keybindings: [Keybinding] = [] {
    // The web merges again too, so a server without a newer default still gets it.
    didSet { rules = Keybindings.merge(keybindings.compactMap(\.rule)) }
  }
  var rules = Keybindings.defaults
  var serverSettings: JSON = .null {
    didSet {
      ThemeStore.shared.adoptDefault(settings: serverSettings, environment: key)
      refreshDraftModel()
    }
  }
  /// Set while composing the first message of a new thread in this project.
  var draftProjectId: String?
  var draftSettings = ComposerSettings(modelSelection: .object([:]), runtimeMode: "full-access", interactionMode: "default")
  /// New-thread workspace: the project folder, or a fresh worktree from `draftBaseRef`.
  var draftUsesWorktree = false
  var draftBaseRef: String?
  var draftBranches: [String] = []
  var actionError: String?
  /// Archived threads by project, loaded on demand like Settings → Archived.
  var archived: [ProjectSection]?

  @ObservationIgnored private var shell = ShellState()
  @ObservationIgnored lazy var notifier = ThreadNotifier { [weak self] threadId in self?.open(threadId: threadId) }
  @ObservationIgnored private lazy var shellPublisher = Coalescer(interval: .milliseconds(250)) {
    [weak self] in self?.publishShell()
  }
  @ObservationIgnored private var connection: RpcConnection?
  /// For views that load signed assets (attachment previews).
  var viewConnection: RpcConnection? { connection }
  @ObservationIgnored private var shellTask: Task<Void, Never>?
  @ObservationIgnored private var configTask: Task<Void, Never>?
  /// The model a new draft got by default, replaced while the user keeps it as
  /// providers and settings arrive after the draft opened.
  @ObservationIgnored private var draftDefaultModel: JSON?
  @ObservationIgnored var capabilities: JSON = .null
  @ObservationIgnored private var reconnectAttempt = 0
  /// While the shell subscription runs; only then may a publish set `phase`.
  @ObservationIgnored private var streamAlive = false

  /// One environment (server). `AppState` holds several.
  let server: ServerAddress
  var key: String { server.httpBase.absoluteString }
  /// Called when this environment opens a thread, so the app selects it.
  @ObservationIgnored var onActivate: (() -> Void)?
  /// Called after each shell publish, so `AppState` can rebuild the grouped sidebar.
  @ObservationIgnored var onShellChanged: (() -> Void)?
  @ObservationIgnored private(set) var subagentCounts: [String: Int] = [:]
  var snapshot: JSON? { shell.snapshot }

  var label: String {
    config["environment"]?["label"]?.string ?? server.httpBase.host ?? key
  }

  /// Set for environments reached through T3 Connect, whose token lasts an hour.
  @ObservationIgnored let lease: RelayLease?

  init(server: ServerAddress, bearer: String, lease: RelayLease? = nil) {
    self.server = server
    self.lease = lease
    installCycleTrigger()
    retryOnActivation()
    lease?.onRenew = { [weak self] bearer in self?.connection?.updateCredential(bearer) }
    if let lease, lease.needsRenewal {
      // Tracked so `disconnect()` during the renewal stops it from connecting.
      shellTask = Task {
        let bearer = (try? await lease.fresh()) ?? bearer
        if !Task.isCancelled { connect(server: server, bearer: bearer) }
      }
    } else {
      connect(server: server, bearer: bearer)
    }
  }

  func disconnect() {
    shellTask?.cancel()
    configTask?.cancel()
    streamAlive = false
    connection?.close()
    thread?.stop()
  }

  func connect(server: ServerAddress, bearer: String) {
    shellTask?.cancel()
    self.connection?.close()
    let connection = RpcConnection(server: server, bearer: bearer)
    self.connection = connection
    self.bearer = bearer
    connection.start()
    phase = .connecting
    streamAlive = false
    configTask?.cancel()
    configTask = followServerConfig(connection)
    // The open thread keeps what it shows and follows the new connection.
    thread?.resubscribe(connection)
    shellTask = Task { [weak self] in
      if let config = try? await connection.call("server.getConfig", payload: [:]) {
        self?.capabilities = config["environment"]?["capabilities"] ?? .null
        self?.providers = ProviderOption.catalog(config)
        self?.config = config
      }
      // New-thread defaults and the environment's default theme read these.
      if let settings = try? await connection.call("server.getSettings", payload: [:]) { self?.serverSettings = settings }
      guard !Task.isCancelled else { return }
      let failure: String
      do {
        var input: [String: JSON] = ["requestCompletionMarker": true]
        if let sequence = self?.shell.snapshot?["snapshotSequence"] { input["afterSequence"] = sequence }
        self?.streamAlive = true
        for try await items in connection.stream("orchestration.subscribeShell", payload: .object(input)) {
          guard let self else { return }
          self.shell.apply(items: items)
          self.shellPublisher.request()
          // Lets scripted measurements open a thread without clicking.
          if self.thread == nil, let id = ProcessInfo.processInfo.environment["T3_OPEN_THREAD"] {
            self.open(threadId: id)
          }
          self.scriptedDraft()
        }
        failure = "The server ended the shell subscription."
      } catch {
        failure = "\(error)"
      }
      // Cancelled by `connect` or `disconnect`, which own the state from here.
      guard !Task.isCancelled, let self else { return }
      // A publish still queued in the coalescer must not report this as live.
      self.streamAlive = false
      self.phase = .failed(failure)
      self.lastFailure = failure.replacingOccurrences(of: "Connection closed: ", with: "")
      // supervisor.ts `retryDelayMs`: a jittered 1–2 s, then doubling to 5
      // minutes while the host stays unreachable, so a laptop does not wake
      // every few seconds for as long as the server is down.
      let attempt = self.reconnectAttempt
      self.reconnectAttempt = attempt + 1
      let ceiling = min(300, pow(2, Double(min(attempt, 9) + 1)))
      try? await Task.sleep(for: .seconds(ceiling / 2 * (1 + Double.random(in: 0...1))), tolerance: .milliseconds(250))
      guard !Task.isCancelled else { return }
      await self.reconnect()
    }
  }

  @ObservationIgnored private var bearer = ""
  /// The last drop's reason, kept while later attempts report "connecting".
  private(set) var lastFailure = ""
  @ObservationIgnored private var activationObserver: NSObjectProtocol?

  private func reconnect() async {
    let bearer = (try? await lease?.fresh()) ?? bearer
    guard !Task.isCancelled else { return }
    connect(server: server, bearer: bearer)
  }

  /// ConnectionWakeups: coming back to the app retries a down server at once
  /// and restarts the backoff, as the web does on focus.
  private func retryOnActivation() {
    activationObserver = NotificationCenter.default.addObserver(
      forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, case .failed = self.phase else { return }
        self.reconnectAttempt = 0
        self.shellTask?.cancel()
        self.shellTask = Task { [weak self] in await self?.reconnect() }
      }
    }
  }

  @ObservationIgnored private var cycleSource: DispatchSourceSignal?

  /// On SIGUSR1, opens each id in `T3_CYCLE_THREADS` for `T3_CYCLE_INTERVAL`
  /// seconds, so a measurement script can drive identical workloads.
  func installCycleTrigger() {
    guard let ids = Debug.environment["T3_CYCLE_THREADS"]?.split(separator: ",").map(String.init)
    else { return }
    let interval = Double(Debug.environment["T3_CYCLE_INTERVAL"] ?? "2") ?? 2
    signal(SIGUSR1, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
    source.setEventHandler { [weak self] in
      Task { @MainActor in
        for id in ids {
          self?.open(threadId: id)
          try? await Task.sleep(for: .seconds(interval))
        }
        Debug.trace("cycle done")
      }
    }
    source.resume()
    cycleSource = source
  }

  func project(_ id: String) -> JSON? {
    shell.snapshot?["projects"]?.array?.first { $0.id == id }
  }

  @ObservationIgnored private var scriptedDraftDone = false

  /// `T3_DRAFT_PROJECT` + `T3_DRAFT_TEXT` (+ optional `T3_DRAFT_INSTANCE`)
  /// launch one new thread through the same path as the composer.
  private func scriptedDraft() {
    guard !scriptedDraftDone, !providers.isEmpty, let projectId = Debug.environment["T3_DRAFT_PROJECT"],
      let text = Debug.environment["T3_DRAFT_TEXT"]
    else { return }
    scriptedDraftDone = true
    startDraft(projectId: projectId)
    if let instance = Debug.environment["T3_DRAFT_INSTANCE"],
      let model = providers.first(where: { $0.id == instance })?.models.first
    {
      draftSettings.modelSelection = ["instanceId": .string(instance), "model": .string(model.id)]
    }
    Debug.trace("draft launch with \(draftSettings.modelSelection.serialized())")
    Task {
      if Debug.environment["T3_DRAFT_WORKTREE"] != nil {
        for _ in 0..<50 where draftBaseRef == nil { try? await Task.sleep(for: .milliseconds(100)) }
        draftUsesWorktree = true
        Debug.trace("draft worktree from \(draftBaseRef ?? "none")")
      }
      let images = (Debug.environment["T3_DRAFT_IMAGE"] ?? "").split(separator: ",").compactMap {
        ImageDraft(url: URL(fileURLWithPath: String($0)))
      }
      // Title generation calls a real model on the user's account; tests skip it.
      await launchDraft(text: text, images: images, generateTitle: false)
      Debug.trace("draft result: thread \(selectedThreadId ?? "none"), error \(actionError ?? "none")")
    }
  }

  func startDraft(projectId: String) {
    onActivate?()
    open(threadId: nil)
    draftProjectId = projectId
    let defaults = newThreadDefaults(projectId: projectId)
    draftSettings = ComposerSettings.defaults(defaults, providers: providers)
    draftDefaultModel = draftSettings.modelSelection
    draftUsesWorktree = defaults.envMode == "worktree"
    draftBaseRef = nil
    draftBranches = []
    Task { await loadDraftBranches(projectId: projectId) }
  }

  private func refreshDraftModel() {
    guard let projectId = draftProjectId, draftSettings.modelSelection == draftDefaultModel else { return }
    let next =
      ComposerSettings.defaultModel(newThreadDefaults(projectId: projectId).modelSelection, providers: providers)
      ?? .object([:])
    draftDefaultModel = next
    if next != draftSettings.modelSelection { draftSettings.modelSelection = next }
  }

  /// Settings → General's new-thread defaults, with the project's overrides.
  func newThreadDefaults(projectId: String) -> NewThreadDefaults {
    NewThreadDefaults.resolve(
      settings: serverSettings, projectId: projectId, project: project(projectId),
      projectHasThreads: (shell.snapshot?["threads"]?.array ?? []).contains { $0["projectId"]?.string == projectId },
      newProjectsRoot: config["newProjectsRoot"]?.string)
  }

  func openInEditor(cwd: String, editor: String) {
    Task { try? await connection?.call("shell.openInEditor", payload: ["cwd": .string(cwd), "editor": .string(editor)]) }
  }

  private func loadDraftBranches(projectId: String) async {
    guard let connection, let root = project(projectId)?["workspaceRoot"]?.string else { return }
    let result = try? await connection.call(
      "vcs.listRefs", payload: ["cwd": .string(root), "refKind": "local", "limit": 200])
    guard draftProjectId == projectId, let refs = result?["refs"]?.array else { return }
    draftBranches = refs.compactMap { $0["name"]?.string }
    let current = refs.first { $0["current"]?.bool == true } ?? refs.first { $0["isDefault"]?.bool == true }
    draftBaseRef = current?["name"]?.string ?? draftBranches.first
  }

  /// packages/client-runtime/src/operations/commands.ts `startThreadTurn` with a
  /// `createThread` bootstrap: one `orchestration.launchThread` call.
  /// False when no thread started, so the composer gives the prompt back.
  @discardableResult
  func launchDraft(text: String, images: [ImageDraft] = [], generateTitle: Bool = true) async -> Bool {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let projectId = draftProjectId, !trimmed.isEmpty || !images.isEmpty, let connection else { return false }
    guard !draftSettings.model.isEmpty else {
      actionError = "No model to send with. Enable a provider in Settings › Providers, then pick a model."
      return false
    }
    let threadId = UUID().uuidString.lowercased()
    let messageId = UUID().uuidString.lowercased()
    let attachments: [JSON]
    do {
      attachments = try await uploadAttachments(images, connection: connection)
    } catch {
      actionError = "Could not upload attachments: \(SendFailure.describe(error))"
      return false
    }
    let input: JSON = [
      "commandId": .string(UUID().uuidString.lowercased()),
      "creationSource": "web",
      "threadId": .string(threadId),
      "projectId": .string(projectId),
      "title": .string(threadTitleSeed(trimmed, images: images.count)),
      "generateTitle": .bool(generateTitle),
      "modelSelection": draftSettings.modelSelection,
      "runtimeMode": .string(draftSettings.runtimeMode),
      "interactionMode": .string(draftSettings.interactionMode),
      "workspaceStrategy": draftUsesWorktree && draftBaseRef != nil
        ? ["type": "worktree", "baseRef": .string(draftBaseRef!)]
        : ["type": "root"],
      "initialMessage": [
        "messageId": .string(messageId), "text": .string(trimmed), "attachments": .array(attachments),
      ],
    ]
    do {
      let result = try await connection.call("orchestration.launchThread", payload: input)
      actionError = nil
      draftProjectId = nil
      open(threadId: result["threadId"]?.string ?? threadId)
      return true
    } catch {
      actionError = "Could not start the thread: \(SendFailure.describe(error))"
      return false
    }
  }

  func reloadConfig() async {
    guard let connection else { return }
    if let config = try? await connection.call("server.getConfig", payload: [:]) {
      self.config = config
      providers = ProviderOption.catalog(config)
    }
    if let settings = try? await connection.call("server.getSettings", payload: [:]) { serverSettings = settings }
  }

  /// For the connection's lifetime, as the web's session does,
  /// `subscribeServerConfig` pushes provider checks, update progress,
  /// keybindings and settings other clients write. Providers still probing at
  /// launch turn ready through this stream.
  private func followServerConfig(_ connection: RpcConnection) -> Task<Void, Never> {
    Task { [weak self] in
      do {
        for try await events in connection.stream("subscribeServerConfig", payload: [:]) {
          guard let self else { return }
          for event in events { self.apply(configEvent: event) }
        }
      } catch {}
    }
  }

  private func apply(configEvent event: JSON) {
    switch event["type"]?.string {
    case "snapshot":
      if let config = event["config"] {
        self.config = config
        providers = ProviderOption.catalog(config)
      }
    case "providerStatuses": if let list = event["payload"]?["providers"] { applyProviders(list) }
    case "settingsUpdated": if let settings = event["payload"]?["settings"] { serverSettings = settings }
    case "keybindingsUpdated":
      if let list = event["payload"]?["keybindings"] { config = config.setting("keybindings", list) }
    default: break
    }
  }

  private func applyProviders(_ list: JSON) {
    config = config.setting("providers", list)
    providers = ProviderOption.catalog(config)
  }

  /// `server.refreshProviders` / `server.updateProvider` both answer with every provider.
  func providerCall(_ method: String, _ payload: JSON) async {
    guard let connection else { return }
    do {
      if let list = try await connection.call(method, payload: payload)["providers"] { applyProviders(list) }
      actionError = nil
    } catch {
      actionError = "\(error)"
    }
  }

  /// The server runs on this Mac, so its paths are this Mac's paths.
  var serverIsLocal: Bool {
    guard let base = connection?.server.httpBase, let host = base.host else { return false }
    return ["localhost", "127.0.0.1", "::1"].contains(host) && !SshEnvironments.shared.isTunnel(base)
  }

  func mutateProject(_ fields: [String: JSON]) async -> Bool {
    guard let connection else { return false }
    var mutation = fields
    mutation["commandId"] = .string(UUID().uuidString.lowercased())
    do {
      _ = try await connection.call("projects.mutate", payload: .object(mutation))
      actionError = nil
      return true
    } catch {
      actionError = "\(error)"
      return false
    }
  }

  func addProject(path: String, title: String?) async {
    let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    let name = title?.trimmingCharacters(in: .whitespacesAndNewlines)
    let projectId = UUID().uuidString.lowercased()
    let created = await mutateProject([
      "type": "project.create", "projectId": .string(projectId),
      "title": .string(name?.isEmpty == false ? name! : URL(fileURLWithPath: trimmed).lastPathComponent),
      "workspaceRoot": .string(trimmed),
    ])
    // CommandPalette.tsx: a new project opens on a new thread draft.
    if created { startDraft(projectId: projectId) }
  }

  func renameProject(_ projectId: String, title: String) async {
    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    _ = await mutateProject(["type": "project.update", "projectId": .string(projectId), "title": .string(trimmed)])
  }

  func removeProject(_ projectId: String) async {
    _ = await mutateProject(["type": "project.delete", "projectId": .string(projectId)])
  }

  struct SearchMatch: Identifiable, Equatable {
    let threadId: String
    let title: String
    let snippet: String
    /// "user", "assistant" or "title".
    var source = ""
    var id: String { threadId + snippet }
  }

  /// Thread titles across the sidebar, for instant local matching.
  var threadTitles: [(id: String, title: String, project: String)] {
    sections.flatMap { section in
      (section.pinned + section.working + section.active + section.snoozed + section.settled).map {
        (id: $0.threadId, title: $0.title, project: section.title)
      }
    }
  }

  /// `orchestration.searchThreads`: server-side matches in titles and messages.
  func searchThreads(_ query: String) async -> [SearchMatch] {
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let connection, trimmed.count >= 2 else { return [] }
    let result = try? await connection.call(
      "orchestration.searchThreads", payload: ["query": .string(String(trimmed.prefix(200))), "limit": 30])
    let titles = Dictionary(threadTitles.map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
    return (result?["matches"]?.array ?? []).compactMap { match in
      guard let id = match["threadId"]?.string else { return nil }
      return SearchMatch(
        threadId: id, title: titles[id] ?? "Thread", snippet: match["snippet"]?.string ?? "",
        source: match["source"]?.string ?? "")
    }
  }

  @ObservationIgnored private var promptCache: [String: (prompts: [String], at: Date)] = [:]

  /// The composer's `@`, `$`, `/` and past-prompt sources for a project (and
  /// the thread's worktree, where its files live).
  func terminal(projectId: String?, threadId: String, worktreePath: String?) -> TerminalModel? {
    guard let connection, let cwd = worktreePath ?? projectId.flatMap({ project($0)?["workspaceRoot"]?.string }) else { return nil }
    return TerminalModel(connection: connection, threadId: threadId, cwd: cwd, worktreePath: worktreePath)
  }

  /// Git panel for a thread: its worktree if it has one, else the project folder.
  func sourceControl(projectId: String?, threadId: String?, worktreePath: String?) -> SourceControlModel? {
    guard let connection, let cwd = worktreePath ?? projectId.flatMap({ project($0)?["workspaceRoot"]?.string }) else { return nil }
    return SourceControlModel(connection: connection, cwd: cwd, threadId: threadId, projectId: projectId)
  }

  func composerAssist(projectId: String?, cwd: String?) -> ComposerAssist {
    let root = cwd ?? projectId.flatMap { project($0)?["workspaceRoot"]?.string }
    return ComposerAssist(
      searchFiles: { [weak self] query in
        guard let self, let connection = self.connection, let root else { return [] }
        let result = try? await connection.call(
          "projects.searchEntries",
          payload: ["cwd": .string(root), "query": .string(String(query.prefix(256))), "limit": 40])
        return (result?["entries"]?.array ?? []).compactMap { $0["path"]?.string }
      },
      recentPrompts: { [weak self] in
        guard let self, let connection = self.connection, let projectId else { return [] }
        // The web's query: stale after a minute; a failed fetch is not cached.
        if let cached = self.promptCache[projectId], Date().timeIntervalSince(cached.at) < 60 { return cached.prompts }
        guard let result = try? await connection.call("orchestration.listRecentPrompts", payload: ["projectId": .string(projectId)])
        else { return self.promptCache[projectId]?.prompts ?? [] }
        let prompts = (result["prompts"]?.array ?? []).compactMap(\.string)
        self.promptCache[projectId] = (prompts, Date())
        return prompts
      })
  }

  func loadArchived() async {
    guard let connection else { return }
    do {
      let snapshot = try await connection.call("orchestration.getArchivedShellSnapshot", payload: [:])
      let titles = Dictionary(
        (snapshot["projects"]?.array ?? []).map { ($0.id ?? "", $0["title"]?.string ?? "") },
        uniquingKeysWith: { first, _ in first })
      var byProject: [String: [JSON]] = [:]
      for thread in snapshot["threads"]?.array ?? [] {
        byProject[thread["projectId"]?.string ?? "", default: []].append(thread)
      }
      archived = byProject.map { projectId, threads in
        let sorted = threads.sorted {
          ($0["archivedAt"]?.string ?? "") > ($1["archivedAt"]?.string ?? "")
        }
        return ProjectSection(
          id: projectId, title: titles[projectId] ?? "Unknown project", pinned: [],
          active: sorted.map { ThreadRow($0, environment: key) }, snoozed: [], settled: [])
      }
      .sorted { $0.title.localizedCompare($1.title) == .orderedAscending }
    } catch {
      actionError = "\(error)"
    }
  }

  struct PullRequestEntry: Identifiable {
    let link: PullRequestLink
    let threadId: String
    let threadTitle: String
    let projectId: String
    var id: String { link.id + threadId }
  }

  /// Every thread's linked pull requests (the web's Pull requests page), open first.
  var allPullRequests: [PullRequestEntry] {
    let entries = (shell.snapshot?["threads"]?.array ?? []).flatMap { thread -> [PullRequestEntry] in
      (thread["pullRequests"]?.array ?? []).filter { $0["source"]?.string != "stack-dismissed" }.compactMap { link in
        guard let url = link["url"]?.string, let host = link["host"]?.string, let repository = link["repository"]?.string
        else { return nil }
        let number = Int(link["number"]?.number ?? 0)
        return PullRequestEntry(
          link: PullRequestLink(
            title: link["snapshot"]?["title"]?.string ?? "\(repository)#\(number)", url: url, host: host,
            repository: repository, number: number, state: link["snapshot"]?["state"]?.string),
          threadId: thread.id ?? "", threadTitle: thread["title"]?.string ?? "",
          projectId: thread["projectId"]?.string ?? "")
      }
    }
    return entries.sorted { ($0.link.state == "open" ? 0 : 1, $0.link.repository, -$0.link.number) < ($1.link.state == "open" ? 0 : 1, $1.link.repository, -$1.link.number) }
  }

  /// Re-derives the sidebar after a client setting changes.
  func refreshSidebar() { publishShell() }

  var canReorderActive: Bool { capabilities["threadActiveReorder"]?.bool == true }

  /// Sidebar drag: Sidebar.logic.ts arranges with `planPinnedReorder` over the
  /// shelf's order keys, keeping other rows' keys reserved.
  func reorder(projectIds: Set<String>, pinned: Bool, orderedIds: [String], movedId: String) async {
    let field = pinned ? "pinOrderKey" : "activeOrderKey"
    let threads = (shell.snapshot?["threads"]?.array ?? []).filter { projectIds.contains($0["projectId"]?.string ?? "") }
    let keys = threads.compactMap { thread -> (id: String, key: String?)? in
      guard let id = thread.id else { return nil }
      let key = thread[field]?.string
      return orderedIds.contains(id) || key != nil ? (id, key) : nil
    }
    for write in ThreadOrder.plan(orderedIds: orderedIds, keysById: keys, movedId: movedId) {
      await perform(pinned ? .reorderPinned(orderKey: write.orderKey) : .reorderActive(orderKey: write.orderKey), threadId: write.id)
    }
  }

  /// The reverses of the latest run of one kind of action, settle, snooze,
  /// unpin or archive, for five seconds (showThreadUndoNotice.ts).
  @ObservationIgnored private var undos: [(action: ThreadAction, threadId: String)] = []
  @ObservationIgnored private var undoExpiry: Task<Void, Never>?
  /// "Settled 2 threads" while `undos` lasts, for the sidebar footer.
  private(set) var undoNotice: String?

  /// `thread.undo`: false when nothing was done in the last five seconds.
  func undoLastAction() -> Bool {
    guard !undos.isEmpty else { return false }
    let pending = undos
    clearUndo()
    Task { for undo in pending { await perform(undo.action, threadId: undo.threadId) } }
    return true
  }

  private func recordUndo(_ action: ThreadAction, threadId: String) {
    guard let reverse = action.undo, let verb = Self.undoVerb(action) else { return }
    if undoNotice?.hasPrefix(verb) != true { undos = [] }
    undos.append((reverse, threadId))
    undoNotice = "\(verb) \(undos.count) thread\(undos.count == 1 ? "" : "s")"
    undoExpiry?.cancel()
    undoExpiry = Task { [weak self] in
      try? await Task.sleep(for: .seconds(5))
      guard !Task.isCancelled else { return }
      self?.clearUndo()
    }
  }

  private func clearUndo() {
    undos = []
    undoNotice = nil
    undoExpiry?.cancel()
  }

  private static func undoVerb(_ action: ThreadAction) -> String? {
    switch action {
    case .settle: "Settled"
    case .snooze: "Snoozed"
    case .unpin: "Unpinned"
    case .archive: "Archived"
    default: nil
    }
  }

  func perform(_ action: ThreadAction, threadId: String) async {
    guard let connection else { return }
    var command = action.command(threadId: threadId)
    command["commandId"] = .string(UUID().uuidString.lowercased())
    do {
      _ = try await connection.call("orchestration.dispatchCommand", payload: .object(command))
      actionError = nil
      recordUndo(action, threadId: threadId)
      if case .delete = action, selectedThreadId == threadId { open(threadId: nil) }
      if case .archive = action, selectedThreadId == threadId { open(threadId: nil) }
      switch action {
      case .unarchive, .delete: if archived != nil { await loadArchived() }
      default: break
      }
    } catch {
      actionError = "\(error)"
    }
  }

  /// threadForkTargets.ts `resolveThreadForkTargets`: each ready provider
  /// instance, on the thread's model when it is the thread's own instance,
  /// else the instance default. Empty without `threadForkToProvider` or a run.
  func forkTargets(_ thread: ThreadRow) -> [(label: String, selection: JSON)] {
    guard capabilities["threadForkToProvider"]?.bool == true, thread.hasRun else { return [] }
    let own = thread.modelSelection
    return (config["providers"]?.array ?? []).compactMap { provider in
      guard provider["enabled"]?.bool != false, provider["availability"]?.string != "unavailable",
        provider["status"]?.string == "ready", let instance = provider["instanceId"]?.string
      else { return nil }
      let models = provider["models"]?.array ?? []
      let slugs = models.compactMap { $0["slug"]?.string }
      if own["instanceId"]?.string == instance, let model = own["model"]?.string, slugs.contains(model) {
        return (provider["displayName"]?.string ?? instance, own)
      }
      let builtIn = models.filter { $0["isCustom"]?.bool != true }
      guard
        let model = (builtIn.first { $0["isDefault"]?.bool == true } ?? builtIn.first ?? models.first)?["slug"]?.string
      else { return nil }
      return (provider["displayName"]?.string ?? instance, ["instanceId": .string(instance), "model": .string(model)])
    }
  }

  /// `useForkThreadTo`: forks, then opens the fork.
  func fork(threadId: String, to selection: JSON) async {
    guard let connection else { return }
    let target = UUID().uuidString.lowercased()
    var command = ThreadCommands.forkTo(sourceThreadId: threadId, targetThreadId: target, modelSelection: selection)
    command["commandId"] = .string(UUID().uuidString.lowercased())
    do {
      _ = try await connection.call("orchestration.dispatchCommand", payload: .object(command))
      actionError = nil
      open(threadId: target)
    } catch {
      actionError = "Could not fork thread: \(error)"
    }
  }

  /// `visit` is false when a reconnect reattaches the open thread: that is no
  /// visit, so it neither marks the thread read nor selects this environment.
  func open(threadId: String?, visit: Bool = true) {
    if threadId != nil, visit {
      draftProjectId = nil
      onActivate?()
    }
    selectedThreadId = threadId
    if let thread {
      thread.stop()
      if let state = thread.resumable { remember(state, for: thread.threadId) }
    }
    guard let threadId, let connection else {
      thread = nil
      return
    }
    let resume = resumeCache.firstIndex { $0.id == threadId }.map { resumeCache.remove(at: $0).state }
      ?? ThreadCache.load(environment: key, threadId: threadId)
    let model = ThreadModel(
      threadId: threadId, environment: key, connection: connection, capabilities: capabilities, resume: resume)
    thread = model
    model.start()
    // Opening a thread marks it read, as the web client does.
    if visit { Task { await perform(.visit, threadId: threadId) } }
  }

  /// Recently left threads, newest last: reopening one shows it at once and
  /// asks the server only for events since, like the web's thread resume cache.
  @ObservationIgnored private var resumeCache: [(id: String, state: ThreadState)] = []

  @ObservationIgnored private var prefetchTask: Task<Void, Never>?

  /// Fetches the listed threads into the disk cache one at a time, so a click
  /// shows them at once. A thread cached since its last update is skipped; an
  /// older copy asks only for the events since.
  func prefetch(_ threadIds: [String]) {
    prefetchTask?.cancel()
    guard let connection else { return }
    let updated = Dictionary(
      (shell.snapshot?["threads"]?.array ?? []).compactMap { thread in
        thread.id.map { ($0, thread["updatedAt"]?.string.flatMap(Sidebar.parse) ?? .infinity) }
      }, uniquingKeysWith: { first, _ in first })
    let stale = threadIds.filter { id in
      guard id != selectedThreadId, let updatedAt = updated[id] else { return false }
      guard let saved = ThreadCache.savedAt(environment: key, threadId: id) else { return true }
      return updatedAt > saved.timeIntervalSince1970 * 1000
    }
    guard !stale.isEmpty else { return }
    prefetchTask = Task { [key] in
      for id in stale where !Task.isCancelled {
        var state = ThreadCache.load(environment: key, threadId: id) ?? ThreadState()
        var fields: [String: JSON] = [
          "threadId": .string(id), "requestCompletionMarker": true,
          "acceptBoundedSnapshot": true, "acceptCompactTurnItems": true,
        ]
        if state.projection != nil { fields["afterSequence"] = .number(state.lastSequence) }
        do {
          for try await items in connection.stream("orchestration.subscribeThread", payload: .object(fields)) {
            state.apply(items: items)
            if items.contains(where: { $0["kind"]?.string == "synchronized" }) { break }
          }
        } catch { continue }
        if !Task.isCancelled { ThreadCache.save(state, environment: key, threadId: id) }
      }
    }
  }

  private func remember(_ state: ThreadState, for threadId: String) {
    resumeCache.removeAll { $0.id == threadId }
    resumeCache.append((threadId, state))
    if resumeCache.count > 8 { resumeCache.removeFirst() }
  }

  private func publishShell() {
    guard let snapshot = shell.snapshot else { return }
    if streamAlive {
      phase = shell.status == .live ? .live : .connecting
      if shell.status == .live { reconnectAttempt = 0 }
    }
    subagentCounts = Sidebar.subagentCounts(snapshot)
    let next = Sidebar.shelves(snapshot, now: Date(), workingShelf: ClientSettings.workingShelf).map {
      ProjectSection($0, environment: key, subagents: { [subagentCounts] _ in subagentCounts })
    }
    if next != sections { sections = next }
    onShellChanged?()
    notifier.observe(snapshot["threads"]?.array ?? [], openThreadId: selectedThreadId)
    Debug.trace("shell \(shell.status.rawValue): \(next.count) projects, \(next.reduce(0) { $0 + $1.threadCount }) threads")
  }
}

@MainActor @Observable
final class ThreadModel {
  let threadId: String
  var rows: [TranscriptRow] = []
  var title = ""
  var running = false
  /// When the active run's work started (ms since 1970), else when this
  /// client sent the prompt the server has not picked up yet.
  var runStartedAt: Double?
  /// ChatView.tsx `localDispatch`: the send time (ms since 1970) and the
  /// latest run then, until a run picks the prompt up.
  private(set) var pendingSend: (at: Double, latestRunId: String?)?
  /// The "Working for" row shows from the send, as on the web.
  var working: Bool { running || pendingSend != nil }
  var error: String?
  var deleted = false
  var settings: ComposerSettings?
  /// The last started run's model, which a provider switch hands context away from.
  var handoffFrom: JSON?
  var pendingRequests: [PendingRequest] = []
  var hasMoreHistory = false
  var queue = QueueState.empty
  /// checkpoints by id (state/threadCheckpoints.ts `deriveThreadCheckpointSummaries`).
  var checkpoints: [String: CheckpointSummary] = [:]
  /// File restore needs an isolated worktree; the server rejects it otherwise.
  var hasWorktree = false
  var projectId: String?
  var worktreePath: String?
  var parentThreadId: String?
  var pullRequestLinks: [PullRequestLink] = []
  var branch: String?
  var subagents: [SubagentSummary] = []
  /// `rows` with each finished turn's work folded behind one "Worked for" row.
  var timeline: [TimelineItem] = []
  /// Side questions by side thread, oldest first (`sideMessages`).
  var sideThreads: [(id: String, messages: [(role: String, text: String)])] = []
  /// Rewind targets, resume and subagent state (ThreadExtras.swift).
  var extras = ThreadExtras()
  @ObservationIgnored private var loadingHistory = false

  @ObservationIgnored private var state = ThreadState()
  @ObservationIgnored private lazy var publisher = Coalescer(
    interval: .milliseconds(100), backgroundInterval: .milliseconds(250)
  ) {
    [weak self] in self?.publish()
  }
  /// Replaced on reconnect (`resubscribe`); the published state stays meanwhile.
  private(set) var connection: RpcConnection
  @ObservationIgnored private let capabilities: JSON
  @ObservationIgnored private var task: Task<Void, Never>?
  @ObservationIgnored private var activeRunId: String?
  @ObservationIgnored private let environment: String
  @ObservationIgnored private var savedSequence: Double?

  init(threadId: String, environment: String, connection: RpcConnection, capabilities: JSON, resume: ThreadState? = nil) {
    self.threadId = threadId
    self.environment = environment
    self.connection = connection
    self.capabilities = capabilities
    if let resume {
      state = resume
      savedSequence = resume.lastSequence
      publish()
    }
  }

  /// What a later reopen can resume from: a loaded, undeleted thread.
  var resumable: ThreadState? { state.projection != nil && state.status != .deleted ? state : nil }

  func start() {
    task = Task { [weak self, connection, threadId] in
      var fields: [String: JSON] = [
        "threadId": .string(threadId),
        "requestCompletionMarker": true,
        "acceptBoundedSnapshot": true,
        "acceptCompactTurnItems": true,
      ]
      if let self, self.state.projection != nil { fields["afterSequence"] = .number(self.state.lastSequence) }
      let input = JSON.object(fields)
      do {
        for try await items in connection.stream("orchestration.subscribeThread", payload: input) {
          guard let self else { return }
          self.state.apply(items: items)
          self.publisher.request()
        }
      } catch {
        // A dropped connection shows once, in the environment's reconnecting banner.
        if case .closed? = error as? RpcError { return }
        // A reconnect cancels the old subscription while this model lives on.
        if error is CancellationError { return }
        self?.error = "\(error)"
      }
    }
  }

  func stop() { task?.cancel() }

  /// Follows the thread on a new connection after a reconnect. The last
  /// published rows, title and settings stay until the new snapshot arrives.
  func resubscribe(_ connection: RpcConnection) {
    task?.cancel()
    self.connection = connection
    state = ThreadState()
    start()
  }

  private func publish() {
    if state.status == .deleted {
      deleted = true
      rows = []
      ThreadCache.remove(environment: environment, threadId: threadId)
      return
    }
    guard let projection = state.projection else { return }
    let visible = projection["visibleTurnItems"]?.array ?? []
    // The web shows only the interrupt's result (MessagesTimeline.logic.ts).
    let nextActive = (projection["runs"]?.array ?? []).last {
      ["preparing", "starting", "running", "waiting"].contains($0["status"]?.string ?? "")
    }?.id
    // A settled thread goes to disk, as the web persists it once the run ends.
    if nextActive == nil, state.lastSequence != savedSequence {
      savedSequence = state.lastSequence
      ThreadCache.save(state, environment: environment, threadId: threadId)
    }
    let nextSubagents = SubagentSummary.from(projection)
    let next = TranscriptRow.grouped(
      visible.compactMap { row in
        // The web shows a checkpoint only as the files its turn changed.
        row["item"].flatMap { item in
          let type = item["type"]?.string
          let unchanged = type == "checkpoint" && (item["files"]?.array ?? []).isEmpty
          return type == "run_interrupt_request" || unchanged ? nil : TranscriptRow(item: item)
        }
      }, agents: nextSubagents, activeRunId: nextActive)
    if next != rows || nextActive != activeRunId {
      let nextTimeline = TimelineItem.build(next, activeRunId: nextActive)
      if nextTimeline != timeline { timeline = nextTimeline }
    }
    if next != rows { rows = next }
    Debug.trace("thread \(state.status.rawValue) seq \(JSON.format(state.lastSequence)): \(next.count) rows")
    let nextTitle = projection["thread"]?["title"]?.string ?? ""
    if nextTitle != title { title = nextTitle }
    let nextSettings = ComposerSettings(thread: projection["thread"])
    if nextSettings != settings { settings = nextSettings }
    let lastRun = (projection["runs"]?.array ?? []).last {
      $0["startedAt"].map { !$0.isNull } == true && $0["status"]?.string != "rolled_back"
    }
    let nextHandoffFrom = visible.isEmpty ? nil : lastRun?["modelSelection"]
    if nextHandoffFrom != handoffFrom { handoffFrom = nextHandoffFrom }
    let worktree = !(projection["thread"]?["worktreePath"] ?? .null).isNull
    let nextProject = projection["thread"]?["projectId"]?.string
    if nextProject != projectId { projectId = nextProject }
    let nextWorktree = projection["thread"]?["worktreePath"]?.string
    if nextWorktree != worktreePath { worktreePath = nextWorktree }
    let links = (projection["thread"]?["pullRequests"]?.array ?? []).filter { $0["source"]?.string != "stack-dismissed" }
      .compactMap { link -> PullRequestLink? in
        guard let url = link["url"]?.string, let host = link["host"]?.string, let repository = link["repository"]?.string
        else { return nil }
        let number = Int(link["number"]?.number ?? 0)
        return PullRequestLink(
          title: link["snapshot"]?["title"]?.string ?? "\(repository)#\(number)", url: url, host: host,
          repository: repository, number: number, state: link["snapshot"]?["state"]?.string,
          checks: link["snapshot"]?["checksState"]?.string)
      }
    if links != pullRequestLinks { pullRequestLinks = links }
    let nextBranch = projection["thread"]?["branch"]?.string
    if nextBranch != branch { branch = nextBranch }
    if nextSubagents != subagents { subagents = nextSubagents }
    let nextParent = projection["thread"]?["lineage"]?["parentThreadId"]?.string
    if nextParent != parentThreadId { parentThreadId = nextParent }
    var grouped: [String: [(String, String)]] = [:]
    var order: [String] = []
    for message in projection["sideMessages"]?.array ?? [] {
      let side = message["sideThreadId"]?.string ?? ""
      if grouped[side] == nil { order.append(side) }
      grouped[side, default: []].append((message["role"]?.string ?? "", message["text"]?.string ?? ""))
    }
    let nextSide = order.map { (id: $0, messages: grouped[$0]!.map { (role: $0.0, text: $0.1) }) }
    if nextSide.map(\.id) != sideThreads.map(\.id) || nextSide.map(\.messages.count) != sideThreads.map(\.messages.count)
      || nextSide.last?.messages.last?.text != sideThreads.last?.messages.last?.text
    {
      sideThreads = nextSide
    }
    if worktree != hasWorktree { hasWorktree = worktree }
    let nextCheckpoints = CheckpointSummary.byId(projection)
    if nextCheckpoints != checkpoints { checkpoints = nextCheckpoints }
    if hasMoreHistory != state.history.hasMoreHistory { hasMoreHistory = state.history.hasMoreHistory }
    let nextExtras = ThreadExtras(projection, rows: next, hasMoreHistory: state.history.hasMoreHistory)
    if nextExtras != extras { extras = nextExtras }
    let nextQueue = QueueState.derive(projection)
    if nextQueue != queue { queue = nextQueue }
    let nextRequests = PendingRequest.pending(in: projection)
    if nextRequests != pendingRequests { pendingRequests = nextRequests }
    let active = (projection["runs"]?.array ?? []).last {
      ["preparing", "starting", "running", "waiting"].contains($0["status"]?.string ?? "")
    }
    activeRunId = active?.id
    let runs = projection["runs"]?.array ?? []
    if let sent = pendingSend, active != nil || (runs.last?.id != sent.latestRunId && runs.last?["status"]?.string != "queued") {
      pendingSend = nil
    }
    // contracts `orchestrationV2RunWorkStartedAt`, else session-logic.ts `deriveActiveWorkStartedAt`'s send time.
    let workStart = active.flatMap { run in
      (run["workStartedAt"]?.string ?? run["startedAt"]?.string ?? run["requestedAt"]?.string).flatMap(Sidebar.parse)
    }
    let nextStart = workStart ?? pendingSend?.at
    if nextStart != runStartedAt { runStartedAt = nextStart }
    if running != (active != nil) {
      running = active != nil
      Debug.trace("run \(running ? "started" : "ended"): \(active?["status"]?.string ?? "idle")")
    }
    scriptedTurn()
    scriptedRequests()
    scriptedHistory()
    scriptedQueue()
  }

  @ObservationIgnored private var scriptedQueueStarted = false

  /// `T3_QUEUE_TEST=1`: while a turn runs, queue two messages, edit, reorder
  /// and cancel through the same methods as the queue panel.
  private func scriptedQueue() {
    guard Debug.environment["T3_QUEUE_TEST"] != nil, running, !scriptedQueueStarted else { return }
    scriptedQueueStarted = true
    Task {
      let show = { (label: String) in
        Debug.trace("queue \(label): \(self.queue.queued.map(\.text)) held=\(self.queue.isHeld) reorder=\(self.queue.canReorder)")
      }
      let settle = { try? await Task.sleep(for: .milliseconds(800)) }
      await send("first queued", delivery: .queue)
      await send("second queued", delivery: .queue)
      await settle(); show("after enqueue")
      if let first = queue.queued.first { await editQueued(first.runId, text: "first edited") }
      await settle(); show("after edit")
      if queue.queued.count == 2 { await moveQueued(queue.queued[1].runId, before: queue.queued[0].runId) }
      await settle(); show("after move")
      if let edited = queue.queued.first(where: { $0.text == "first edited" }) { await cancelQueued(edited.runId) }
      await settle(); show("after cancel")
    }
  }

  @ObservationIgnored private var scriptedHistoryDone = false

  /// `T3_LOAD_HISTORY=N` loads N earlier pages once the thread is live.
  private func scriptedHistory() {
    guard !scriptedHistoryDone, state.status == .live,
      let pages = Int(Debug.environment["T3_LOAD_HISTORY"] ?? "")
    else { return }
    scriptedHistoryDone = true
    Task {
      for _ in 0..<pages where hasMoreHistory { await loadEarlier() }
      Debug.trace("history done: \(rows.count) rows, more: \(hasMoreHistory)")
    }
  }

  @ObservationIgnored private var scriptedAnswered: Set<String> = []

  /// `T3_REQUEST_DECISION` approves (or declines) pending approvals and
  /// `T3_REQUEST_ANSWER=first` picks each question's first option, after
  /// `T3_REQUEST_DELAY` seconds. Same calls as the request card's buttons.
  private func scriptedRequests() {
    let decision = Debug.environment["T3_REQUEST_DECISION"]
    let answerFirst = Debug.environment["T3_REQUEST_ANSWER"] == "first"
    guard decision != nil || answerFirst else { return }
    let delay = Double(Debug.environment["T3_REQUEST_DELAY"] ?? "0") ?? 0
    for request in pendingRequests where !scriptedAnswered.contains(request.id) {
      scriptedAnswered.insert(request.id)
      Debug.trace("pending request \(request.id): \(request.kind)")
      Task {
        try? await Task.sleep(for: .seconds(delay))
        switch request.kind {
        case .approval:
          if let decision { await respond(to: request.id, decision: decision) }
        case .input(let questions):
          guard answerFirst else { return }
          var answers: [String: JSON] = [:]
          for question in questions { answers[question.id] = .string(question.options.first?.value ?? "") }
          await answer(request: request.id, answers: answers)
        }
      }
    }
  }

  @ObservationIgnored private var scriptedSent = false
  @ObservationIgnored private var scriptedStopped = false

  /// `T3_SEND_TEXT` sends once after the thread is live; `T3_STOP_AFTER`
  /// stops that run N seconds after it starts. Same paths as Send and Stop.
  private func scriptedTurn() {
    guard state.status == .live, let text = Debug.environment["T3_SEND_TEXT"] else { return }
    if !scriptedSent {
      scriptedSent = true
      Debug.trace("sending scripted prompt")
      Task { await send(text) }
    } else if running, !scriptedStopped, let delay = Double(Debug.environment["T3_STOP_AFTER"] ?? "") {
      scriptedStopped = true
      Task {
        try? await Task.sleep(for: .seconds(delay))
        Debug.trace("stopping run")
        await interrupt()
      }
    }
  }

  func cancelQueued(_ runId: String) async { await dispatch(ThreadCommands.cancelQueued(threadId: threadId, runId: runId)) }

  func editQueued(_ runId: String, text: String) async {
    await dispatch(ThreadCommands.editQueued(threadId: threadId, runId: runId, text: text))
  }

  func moveQueued(_ runId: String, before: String?) async {
    await dispatch(ThreadCommands.moveQueued(threadId: threadId, runId: runId, before: before))
  }

  func promoteQueued(_ runId: String) async {
    guard let target = queue.activeRunId else { return }
    await dispatch(ThreadCommands.promoteQueued(threadId: threadId, runId: runId, targetRunId: target))
  }

  func resumeQueue() async { await dispatch(ThreadCommands.resumeQueue(threadId: threadId)) }

  /// False when nothing was sent, so the composer gives the prompt back.
  @discardableResult
  func send(_ text: String, images: [ImageDraft] = [], delivery: ThreadCommands.Delivery = .auto) async -> Bool {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty || !images.isEmpty else { return true }
    if images.isEmpty, trimmed.hasPrefix("!"), trimmed.count > 1 {
      await runShell(String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces))
      return true
    }
    let messageId = UUID().uuidString.lowercased()
    if !running {
      pendingSend = (Date().timeIntervalSince1970 * 1000, state.projection?["runs"]?.array?.last?.id)
      runStartedAt = pendingSend?.at
    }
    let attachments: [JSON]
    do {
      attachments = try await uploadAttachments(images, connection: connection)
    } catch {
      self.error = "Could not upload attachments: \(SendFailure.describe(error))"
      pendingSend = nil
      return false
    }
    let sent = await dispatch(
      ThreadCommands.send(
        threadId: threadId, messageId: messageId, text: trimmed, attachments: attachments,
        serverResolved: capabilities["serverResolvedCommandContext"]?.bool == true, activeRunId: activeRunId,
        delivery: running ? delivery : .auto))
    if !sent { pendingSend = nil }
    return sent
  }

  func interrupt() async {
    guard
      let command = ThreadCommands.stop(
        threadId: threadId, serverStops: capabilities["threadStop"]?.bool == true, activeRunId: activeRunId)
    else { return }
    await dispatch(command)
  }

  /// threads.ts `loadEarlier`: one page of older timeline rows over HTTP.
  func loadEarlier() async {
    guard !loadingHistory, let cursor = state.history.historyCursor else { return }
    loadingHistory = true
    defer { loadingHistory = false }
    let path = "/api/orchestration/threads/\(threadId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(["/"])) ?? threadId)/history"
    do {
      let page = try await connection.get(path, query: ["cursor": cursor])
      guard state.history.historyCursor == cursor else { return }
      state.applyHistoryPage(page)
      Debug.trace("history page: \(page["items"]?.array?.count ?? 0) rows, more: \(state.history.hasMoreHistory)")
      publish()
    } catch {
      self.error = "Could not load earlier messages: \(error)"
    }
  }

  /// DiffPanel.tsx: one turn is `toTurnCount - 1 ... toTurnCount`; the whole
  /// thread is `getFullThreadDiff` up to the latest turn.
  struct CheckpointUnavailable: Error, CustomStringConvertible {
    var description: String { "This turn's checkpoint is not available." }
  }

  func diff(checkpointId: String?) async throws -> String {
    if let checkpointId {
      guard let checkpoint = checkpoints[checkpointId] else {
        throw CheckpointUnavailable()
      }
      let result = try await connection.call(
        "orchestration.getTurnDiff",
        payload: [
          "threadId": .string(threadId),
          "fromTurnCount": .number(Double(max(0, checkpoint.turnCount - 1))),
          "toTurnCount": .number(Double(checkpoint.turnCount)),
        ])
      return result["diff"]?.string ?? ""
    }
    let latest = checkpoints.values.map(\.turnCount).max() ?? 0
    let result = try await connection.call(
      "orchestration.getFullThreadDiff",
      payload: ["threadId": .string(threadId), "toTurnCount": .number(Double(latest))])
    return result["diff"]?.string ?? ""
  }

  /// One command row's output (state/commandOutput.ts `applyCommandOutputFrame`).
  func commandOutput(itemId: String) -> AsyncThrowingStream<(text: String, running: Bool), Error> {
    let frames = connection.stream(
      "orchestration.subscribeCommandOutput", payload: ["threadId": .string(threadId), "itemId": .string(itemId)])
    // Each element carries the whole output, so a slow reader only needs the latest.
    return AsyncThrowingStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
      let task = Task {
        var output = TerminalOutputState.empty
        do {
          for try await chunk in frames {
            var running = true
            for frame in chunk {
              var base = frame["kind"]?.string == "replace" ? TerminalOutputState.empty : output
              base.truncated = base.truncated || frame["truncated"]?.bool == true
              output = TerminalOutput.append(base, frame["text"]?.string ?? "")
              running = frame["running"]?.bool ?? false
            }
            continuation.yield((TerminalOutput.plainText(output.string), running))
          }
          continuation.finish()
        } catch {
          continuation.finish(throwing: error)
        }
      }
      continuation.onTermination = { _ in task.cancel() }
    }
  }

  struct FindResult: Equatable {
    var total = 0
    var index = 0
    var entryId: String?
    /// Rows near the active match that also hold matches (`navigation`).
    var rows: Set<String> = []
  }

  /// `orchestration.searchThread`: the `index`-th match across the whole
  /// thread, paging in history until its row is loaded.
  func find(_ query: String, index: Int) async -> FindResult {
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return FindResult() }
    guard
      let result = try? await connection.call(
        "orchestration.searchThread",
        payload: ["threadId": .string(threadId), "query": .string(String(trimmed.prefix(200))), "index": .number(Double(max(0, index)))])
    else { return FindResult() }
    let entryId = result["match"]?["entryId"]?.string
    let rowId = { (entry: String?) in self.rows.first { $0.id == entry || ($0.messageId != nil && $0.messageId == entry) }?.id }
    let row = { rowId(entryId) }
    var pages = 0
    while entryId != nil, row() == nil, hasMoreHistory, pages < 20 {
      await loadEarlier()
      pages += 1
    }
    let nearby = (result["navigation"]?.array ?? []).compactMap { rowId($0["entryId"]?.string) }
    return FindResult(
      total: Int(result["totalMatches"]?.number ?? 0), index: Int(result["activeIndex"]?.number ?? 0), entryId: row(),
      rows: Set(nearby + [row()].compactMap { $0 }))
  }

  static let planPrefix = "PLEASE IMPLEMENT THIS PLAN:\n"

  /// ChatView.tsx: implement a proposed plan here (leaving plan mode) with a
  /// `sourcePlanRef`.
  func implementPlan(planId: String, markdown: String) async {
    if settings?.interactionMode == "plan" { await setInteractionMode("default") }
    await dispatch(
      ThreadCommands.implementPlan(
        threadId: threadId, planThreadId: threadId, planId: planId,
        text: Self.planPrefix + markdown.trimmingCharacters(in: .whitespacesAndNewlines)))
  }

  /// Implement in a new thread: create it, then start its first turn from the plan.
  func implementPlanInNewThread(planId: String, markdown: String) async -> String? {
    guard let projectId, let settings else { return nil }
    let newThread = UUID().uuidString.lowercased()
    do {
      try await call(
        ThreadCommands.create(
          threadId: newThread, projectId: projectId, title: "Implement: \(String(title.prefix(40)))",
          modelSelection: settings.modelSelection, runtimeMode: settings.runtimeMode, worktreePath: worktreePath))
      try await call(
        ThreadCommands.implementPlan(
          threadId: newThread, planThreadId: threadId, planId: planId,
          text: Self.planPrefix + markdown.trimmingCharacters(in: .whitespacesAndNewlines)))
      return newThread
    } catch {
      self.error = "\(error)"
      return nil
    }
  }

  /// `thread.fork` from a finished run; returns the new thread id. History a
  /// fork copied names its own source thread, which owns that run.
  func fork(runId: String?, sourceThreadId: String? = nil) async -> String? {
    let target = UUID().uuidString.lowercased()
    do {
      try await call(
        ThreadCommands.fork(sourceThreadId: sourceThreadId ?? threadId, targetThreadId: target, runId: runId))
      return target
    } catch {
      self.error = "\(error)"
      return nil
    }
  }

  func askSide(_ text: String, sideThreadId: String?) async {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    let messageId = UUID().uuidString.lowercased()
    await dispatch(ThreadCommands.askSide(threadId: threadId, sideThreadId: sideThreadId, messageId: messageId, text: trimmed))
  }

  func deleteSide(_ sideThreadId: String) async {
    await dispatch(ThreadCommands.deleteSide(threadId: threadId, sideThreadId: sideThreadId))
  }

  /// A `!command` from the composer runs in the thread's directory, not the agent.
  func runShell(_ command: String) async {
    await dispatch(ThreadCommands.runShell(threadId: threadId, command: command))
  }

  /// Returns false when the URL is not a recognizable pull request link.
  func linkPullRequest(_ url: String) async -> Bool {
    guard let command = ThreadCommands.linkPullRequest(threadId: threadId, url: url) else { return false }
    await dispatch(command)
    return true
  }

  func unlinkPullRequest(_ link: PullRequestLink) async {
    await dispatch(
      ThreadCommands.unlinkPullRequest(threadId: threadId, host: link.host, repository: link.repository, number: link.number))
  }

  func setModelSelection(_ selection: JSON) async {
    await dispatch(ThreadCommands.setModel(threadId: threadId, selection: selection))
  }

  func setRuntimeMode(_ mode: String) async {
    await dispatch(ThreadCommands.setRuntimeMode(threadId: threadId, mode: mode))
  }

  func setInteractionMode(_ mode: String) async {
    await dispatch(ThreadCommands.setInteractionMode(threadId: threadId, mode: mode))
  }

  func respond(to request: String, decision: String) async {
    await dispatch(ThreadCommands.approve(threadId: threadId, requestId: request, decision: decision))
  }

  /// `answers` maps question id to an option value, a list of them, or free text
  /// (apps/web/src/pendingUserInput.ts `buildPendingUserInputAnswers`).
  func answer(request: String, answers: [String: JSON]) async {
    await dispatch(ThreadCommands.answer(threadId: threadId, requestId: request, answers: answers))
  }

  func dismiss(request: String) async {
    await dispatch(ThreadCommands.dismiss(threadId: threadId, requestId: request))
  }

  /// Sends one `ThreadCommands` command; throws so multi-step actions can stop.
  func call(_ command: [String: JSON]) async throws {
    var command = command
    command["commandId"] = .string(UUID().uuidString.lowercased())
    let result = try await connection.call("orchestration.dispatchCommand", payload: .object(command))
    Debug.trace("dispatched \(command["type"]?.string ?? ""): \(result.serialized())")
  }

  @discardableResult
  func dispatch(_ command: [String: JSON]) async -> Bool {
    do {
      try await call(command)
      error = nil
      return true
    } catch {
      self.error = SendFailure.describe(error)
      Debug.trace("dispatch failed: \(error)")
      return false
    }
  }
}

/// Runs `action` at most once per `interval`: immediately when idle, otherwise
/// once at the end of the interval. State still applies every stream item;
/// only SwiftUI hears about it less often, which is where streaming energy goes.
@MainActor final class Coalescer {
  private let foregroundInterval: Duration
  private let backgroundInterval: Duration
  private let action: () -> Void
  /// Slower while another app has focus: the window is visible but not watched closely.
  private var interval: Duration {
    NSApplication.shared.isActive ? foregroundInterval : backgroundInterval
  }
  private var last: ContinuousClock.Instant?
  private var scheduled = false

  init(interval: Duration, backgroundInterval: Duration? = nil, action: @escaping () -> Void) {
    foregroundInterval = interval
    self.backgroundInterval = backgroundInterval ?? interval
    self.action = action
  }

  func request() {
    // Nobody can see the window: keep state current, render once it shows.
    guard Visibility.shared.visible else {
        Visibility.shared.pending[ObjectIdentifier(self)] = { [weak self] in self?.fire() }
      return
    }
    guard !scheduled else { return }
    if let last, ContinuousClock.now - last < interval {
      scheduled = true
      Task { @MainActor [weak self] in
        guard let self else { return }
        // Tolerance lets the system batch this wakeup with others.
        try? await Task.sleep(until: last + self.interval, tolerance: .milliseconds(20))
        self.scheduled = false
        self.fire()
      }
    } else {
      fire()
    }
  }

  private func fire() {
    last = .now
    action()
  }
}

/// Whether any part of the app is on screen. Rendering is the bulk of the
/// energy an agent stream costs, so occluded apps defer it entirely.
@MainActor final class Visibility {
  static let shared = Visibility()
  /// Whether anyone can see the app: some window is on screen, and the screen
  /// is neither locked nor asleep (a locked screen sends no occlusion change).
  var visible: Bool {
    Debug.environment["T3_ALWAYS_VISIBLE"] != nil
      || (!locked && !asleep && NSApplication.shared.occlusionState.contains(.visible))
  }
  var pending: [ObjectIdentifier: () -> Void] = [:]
  private var locked = false
  private var asleep = false

  private init() {
    let center = NotificationCenter.default
    center.addObserver(forName: NSApplication.didChangeOcclusionStateNotification, object: nil, queue: .main) { _ in
      MainActor.assumeIsolated { Visibility.shared.update() }
    }
    let lock = { (locked: Bool) in
      { (_: Notification) in MainActor.assumeIsolated { Visibility.shared.locked = locked; Visibility.shared.update() } }
    }
    let sleep = { (asleep: Bool) in
      { (_: Notification) in MainActor.assumeIsolated { Visibility.shared.asleep = asleep; Visibility.shared.update() } }
    }
    let distributed = DistributedNotificationCenter.default()
    distributed.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main, using: lock(true))
    distributed.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main, using: lock(false))
    let workspace = NSWorkspace.shared.notificationCenter
    workspace.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main, using: sleep(true))
    workspace.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main, using: sleep(false))
  }

  /// Installs the observers at launch, so no change is missed.
  static func start() { _ = shared }

  private func update() {
    let visible = visible
    Debug.trace("app \(visible ? "visible" : "occluded")")
    guard visible else { return }
    let flush = pending
    pending = [:]
    for action in flush.values { action() }
  }
}

/// Per-Mac preferences, like the web client's client settings.
enum ClientSettings {
  static var workingShelf: Bool {
    get { UserDefaults.standard.bool(forKey: "workingShelf") }
    set { UserDefaults.standard.set(newValue, forKey: "workingShelf") }
  }

  /// SidebarProjectGroupingMode: `repository`, `repository_path` or `separate`.
  static var projectGrouping: String {
    get { UserDefaults.standard.string(forKey: "projectGrouping") ?? "repository" }
    set { UserDefaults.standard.set(newValue, forKey: "projectGrouping") }
  }

  static var notifications: Bool {
    get { UserDefaults.standard.object(forKey: "notifications") as? Bool ?? true }
    set { UserDefaults.standard.set(newValue, forKey: "notifications") }
  }

  /// `followUpBehavior`: what sending does while a turn runs. The alternate
  /// shortcut (⌘↩) or a ⌘-click does the other.
  static var followUpBehavior: ThreadCommands.Delivery {
    get { UserDefaults.standard.string(forKey: "followUpBehavior") == "steer" ? .steer : .queue }
    set { UserDefaults.standard.set(newValue.rawValue, forKey: "followUpBehavior") }
  }
}

struct PullRequestLink: Equatable, Identifiable {
  let title: String
  let url: String
  let host: String
  let repository: String
  let number: Int
  let state: String?
  /// Snapshot `checksState`: passing, failing or pending.
  var checks: String? = nil
  var id: String { "\(host)/\(repository)#\(number)" }
}

/// Every connected environment and which one the window shows.
@MainActor @Observable
final class AppState {
  var environments: [AppModel] = []
  var selectedKey: String? {
    didSet { if selectedKey != oldValue { rebuildSidebar() } }
  }
  /// Every environment's projects, grouped by repository (Sidebar.tsx project groups).
  var sidebar: [ProjectSection] = []
  var pairingError: String?
  var pairing = false
  /// The server this app starts and connects to (LocalBackend.swift).
  let localBackend = LocalBackend()

  var current: AppModel? { environments.first { $0.key == selectedKey } ?? environments.first }

  init() {
    // Scripted runs pair from the environment and never touch the keychain:
    // every rebuild changes the binary's signature and re-prompts for access.
    if let links = ProcessInfo.processInfo.environment["T3_PAIRING_URL"] {
      Task { for link in links.split(separator: ",") { await pair(String(link), remember: false) } }
      return
    }
    // `T3_SKIP_SAVED_SERVERS` keeps scripted runs of the local server off the keychain.
    guard Debug.environment["T3_SKIP_SAVED_SERVERS"] == nil else {
      startLocalBackend()
      return
    }
    Task {
      for (server, bearer) in await Self.loadSavedServers() {
        add(AppModel(server: server, bearer: bearer, lease: RelayLease.restore(server: server, bearer: bearer)))
      }
      startLocalBackend()
    }
  }

  /// Keychain reads can block for a while at launch, so they stay off the main actor.
  @concurrent nonisolated private static func loadSavedServers() async -> [(ServerAddress, String)] {
    let saved = CredentialStore.loadAll()
    // `RpcConnection` reads the proof key for relay-minted tokens.
    if saved.contains(where: { $0.1.hasPrefix("DPoP ") }) { _ = DPoPKey.stored }
    return saved
  }

  func add(_ environment: AppModel) {
    environment.onActivate = { [weak self, weak environment] in
      guard let self, let environment else { return }
      if self.selectedKey != environment.key {
        self.current?.open(threadId: nil)
        self.selectedKey = environment.key
      }
    }
    environment.onShellChanged = { [weak self] in self?.rebuildSidebar() }
    environments.append(environment)
    if selectedKey == nil { selectedKey = environment.key }
  }

  func environment(_ key: String) -> AppModel? { environments.first { $0.key == key } }

  /// The server's own name, plus host and port when two servers share it.
  func label(_ environment: AppModel) -> String {
    let base = environment.label
    guard environments.contains(where: { $0 !== environment && $0.label == base }) else { return base }
    return "\(base) (\(address(environment)))"
  }

  /// Where the server is: host and port, or the SSH host behind a local tunnel.
  func address(_ environment: AppModel) -> String {
    let url = environment.server.httpBase
    if let target = SshEnvironments.shared.target(for: url) { return target.hostSpec }
    return [url.host, url.port.map(String.init)].compactMap { $0 }.joined(separator: ":")
  }

  func rebuildSidebar() {
    let live = environments.compactMap { model in model.snapshot.map { (key: model.key, snapshot: $0) } }
    let preferred = current?.key
    let next = Sidebar.shelves(
      environments: live, groupingMode: ClientSettings.projectGrouping, preferredEnvironment: preferred, now: Date(),
      workingShelf: ClientSettings.workingShelf, sortOrder: ClientSettings.projectSortOrder
    ).map { shelves in
      let others = Set(shelves.members.map(\.environment)).subtracting([preferred ?? ""])
      return ProjectSection(
        shelves, environment: "", subagents: { self.environment($0)?.subagentCounts ?? [:] },
        otherEnvironments: environments.filter { others.contains($0.key) }.map(label))
    }
    if next != sidebar { sidebar = next }
  }

  /// Sidebar order across every environment, for previous / next / jump commands.
  var orderedThreads: [ThreadRow] { sidebar.flatMap { $0.pinned + $0.working + $0.active } }

  func open(_ row: ThreadRow) { environment(row.environment)?.open(threadId: row.threadId) }

  func openRelative(_ offset: Int) {
    let rows = orderedThreads
    guard !rows.isEmpty else { return }
    let current = selectionTag.flatMap { tag in rows.firstIndex { $0.id == tag } } ?? (offset > 0 ? -1 : 0)
    open(rows[(current + offset + rows.count) % rows.count])
  }

  /// Opened threads, for `navigation.back` / `forward` (the web's router history).
  @ObservationIgnored private var history: [String] = []
  @ObservationIgnored private var historyIndex = -1

  func recordVisit() {
    guard let tag = selectionTag, history[safe: historyIndex] != tag else { return }
    history = Array(history.prefix(historyIndex + 1).suffix(99)) + [tag]
    historyIndex = history.count - 1
  }

  func navigate(_ step: Int) -> Bool {
    guard let tag = history[safe: historyIndex + step] else { return false }
    historyIndex += step
    select(tag: tag)
    return true
  }

  func pair(_ text: String, remember: Bool = true) async {
    guard let (server, credential) = Auth.parsePairingURL(text) else {
      pairingError = "That is not a pairing link."
      return
    }
    pairing = true
    defer { pairing = false }
    do {
      let bearer = try await Auth.exchange(server: server, credential: credential)
      if remember { CredentialStore.save(server: server, bearer: bearer) }
      if let existing = environments.first(where: { $0.key == server.httpBase.absoluteString }) { remove(existing, forget: false) }
      add(AppModel(server: server, bearer: bearer))
      selectedKey = server.httpBase.absoluteString
      pairingError = nil
    } catch {
      pairingError = "\(error)"
    }
  }

  func remove(_ environment: AppModel, forget: Bool = true) {
    environment.disconnect()
    environment.lease?.cancel()
    if forget {
      CredentialStore.remove(server: environment.server)
      RelayLease.forget(environment.server)
      Task { await SshEnvironments.shared.forget(environment.server.httpBase) }
    }
    environments.removeAll { $0 === environment }
    if selectedKey == environment.key { selectedKey = environments.first?.key }
    rebuildSidebar()
  }

  /// List selection across environments: "<environment>|<thread>".
  var selectionTag: String? {
    guard let current, let thread = current.selectedThreadId else { return nil }
    return "\(current.key)|\(thread)"
  }

  func select(tag: String?) {
    guard let tag, let split = tag.firstIndex(of: "|") else { return }
    let key = String(tag[..<split])
    environments.first { $0.key == key }?.open(threadId: String(tag[tag.index(after: split)...]))
  }
}
