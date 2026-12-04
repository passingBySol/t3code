import SwiftUI
import T3Core
import T3Net

/// One pull request's detail, conversation, checks, diff and review guide
/// (apps/web/src/components/pullRequest/PullRequestDetailPanel.tsx).
@MainActor @Observable
final class PullRequestModel {
  let ref: PullRequestRef
  let connection: RpcConnection
  var detail: JSON?
  var activity: JSON?
  var guide: JSON?
  var files: [DiffFile]?
  var diffTruncated = false
  var error: String?
  var busy = false

  init(ref: PullRequestRef, connection: RpcConnection) {
    self.ref = ref
    self.connection = connection
  }

  func load() async {
    let payload = JSON.object(ref.payload)
    async let detail = connection.call("pullRequests.detail", payload: payload)
    async let activity = try? connection.call("pullRequests.activity", payload: payload)
    async let guide = try? connection.call("pullRequests.reviewGuide", payload: payload)
    do {
      self.detail = try await detail
      error = nil
    } catch {
      self.error = Self.message(error)
    }
    self.activity = await activity
    self.guide = await guide
  }

  /// The diff arrives in slices; a large change can take several.
  func loadDiff() async {
    var patch = ""
    var cursor: String?
    do {
      for _ in 0..<20 {
        let slice = try await connection.post("/api/pull-requests/diff", body: ref.diff(cursor: cursor))
        patch += slice["patch"]?.string ?? ""
        diffTruncated = diffTruncated || slice["truncated"]?.bool == true
        cursor = slice["nextCursor"]?.string
        if cursor == nil { break }
      }
      files = await DiffFile.parsed(patch)
    } catch {
      self.error = Self.message(error)
      files = []
    }
  }

  func comment(_ body: String) async -> Bool { await mutate("pullRequests.comment", ref.comment(body)) }

  func review(verdict: String, body: String) async -> Bool {
    await mutate("pullRequests.submitReview", ref.review(verdict: verdict, body: body))
  }

  func run(_ action: String, mergeMethod: String? = nil) async {
    _ = await mutate("pullRequests.runAction", ref.action(action, mergeMethod: mergeMethod))
  }

  /// Spends a model turn on the server's account, so only on request.
  func generateGuide() async {
    busy = true
    defer { busy = false }
    do {
      guide = try await connection.call("pullRequests.generateReviewGuide", payload: .object(ref.payload))
    } catch {
      self.error = Self.message(error)
    }
  }

  private func mutate(_ method: String, _ payload: JSON) async -> Bool {
    busy = true
    defer { busy = false }
    do {
      _ = try await connection.call(method, payload: payload)
      error = nil
      await load()
      return true
    } catch {
      self.error = Self.message(error)
      return false
    }
  }

  static func message(_ error: Error) -> String {
    if case RpcError.failure(let cause) = error,
      let message = cause.array?.first?["error"]?["message"]?.string ?? cause["message"]?.string
    {
      return message
    }
    return "\(error)"
  }

  /// Actions the viewer may run in this state (PullRequestDetailPanel action bar).
  var availableActions: [String] {
    guard let detail else { return [] }
    let allowed = Set((detail["viewerPermissions"]?["actions"]?.array ?? []).compactMap(\.string))
    let state = detail["state"]?.string
    let draft = detail["isDraft"]?.bool == true
    let candidates: [String] =
      switch state {
      case "open": draft ? ["ready", "close"] : ["merge", "draft", "close"]
      case "closed": ["reopen", "delete-branch"]
      case "merged": ["delete-branch"]
      default: []
      }
    return candidates.filter(allowed.contains)
  }

  var mergeMethods: [String] {
    let capabilities = detail?["mergeCapabilities"]
    return ["squash", "merge", "rebase"].filter { capabilities?[$0]?.bool == true }
  }

  var verdicts: [String] { (detail?["viewerPermissions"]?["verdicts"]?.array ?? []).compactMap(\.string) }
  var canComment: Bool { detail?["viewerPermissions"]?["comment"]?.bool == true }
}

struct PullRequestDetailView: View {
  @State var model: PullRequestModel
  var initialTab = Tab.conversation
  let close: () -> Void
  @State private var tab = Tab.conversation

  enum Tab: String, CaseIterable { case conversation = "Conversation", checks = "Checks", files = "Files", guide = "Guide" }

  var body: some View {
    VStack(spacing: 0) {
      header
      Divider()
      if let error = model.error {
        Text(error).font(.ui(.callout)).foregroundStyle(.red).textSelection(.enabled).padding(Zoom.px(8))
      }
      if model.detail == nil, model.error == nil {
        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        switch tab {
        case .conversation: conversation
        case .checks: checks
        case .files: filesTab
        case .guide: guideTab
        }
      }
    }
    .frame(minWidth: Zoom.px(760), minHeight: Zoom.px(560))
    .task {
      tab = initialTab
      await model.load()
    }
    .shortcutHandlers(handlers)
  }

  /// PullRequestDetailPanel.tsx: `#123`; _chat.pull-requests.tsx: the PR's URL.
  private var handlers: [String: () -> Bool] {
    let copy = { (text: String?) -> Bool in
      guard let text else { return false }
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(text, forType: .string)
      return true
    }
    return [
      "pullRequest.copyNumber": { copy("#\(model.ref.number)") },
      "thread.copyReference": { copy(model.detail?["url"]?.string) },
    ]
  }

  private var header: some View {
    let detail = model.detail
    return VStack(alignment: .leading, spacing: Zoom.px(6)) {
      HStack(alignment: .firstTextBaseline) {
        Text(detail?["title"]?.string ?? "\(model.ref.repository)#\(model.ref.number)").font(.ui(.title3).bold())
        Text("#\(model.ref.number)").foregroundStyle(.secondary)
        Spacer()
        if model.busy { ProgressView().controlSize(.small) }
        actionsMenu
        if let url = detail?["url"]?.string.flatMap(URL.init(string:)) { Link("Open on host", destination: url) }
        Button("Done", action: close).keyboardShortcut(.cancelAction)
      }
      if let detail {
        HStack(spacing: Zoom.px(8)) {
          PullRequestStateBadge(state: detail["state"]?.string, draft: detail["isDraft"]?.bool == true)
          Text("\(detail["author"]?["login"]?.string ?? "someone") \(Self.verb(detail["state"]?.string)) \(detail["headBranch"]?.string ?? "") into \(detail["baseBranch"]?.string ?? "")")
            .foregroundStyle(.secondary)
          Text("+\(Int(detail["additions"]?.number ?? 0))").foregroundStyle(.green)
          Text("−\(Int(detail["deletions"]?.number ?? 0))").foregroundStyle(.red)
          Text("\(Int(detail["changedFiles"]?.number ?? 0)) files").foregroundStyle(.secondary)
        }
        .font(.ui(.callout))
      }
      Picker("", selection: $tab) {
        ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
      }
      .pickerStyle(.segmented)
      .labelsHidden()
    }
    .padding()
  }

  @ViewBuilder private var actionsMenu: some View {
    let actions = model.availableActions
    if !actions.isEmpty {
      Menu("Actions") {
        ForEach(actions, id: \.self) { action in
          if action == "merge" {
            ForEach(model.mergeMethods, id: \.self) { method in
              Button(method == "merge" ? "Merge" : method == "squash" ? "Squash and merge" : "Rebase and merge") {
                Task { await model.run("merge", mergeMethod: method) }
              }
            }
          } else {
            Button(Self.actionTitles[action] ?? action) { Task { await model.run(action) } }
          }
        }
      }
      .fixedSize()
    }
  }

  static func verb(_ state: String?) -> String {
    state == "merged" ? "merged" : state == "closed" ? "wanted to merge" : "wants to merge"
  }

  static let actionTitles = [
    "ready": "Ready for review", "draft": "Convert to draft", "close": "Close", "reopen": "Reopen",
    "delete-branch": "Delete branch",
  ]

  private var conversation: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: Zoom.px(14)) {
        let body = model.detail?["body"]?.string ?? ""
        GroupBox {
          if body.isEmpty {
            Text("No description.").foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
          } else {
            MarkdownView(text: body).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
          }
        }
        ForEach(timeline, id: \.id) { entry in
          VStack(alignment: .leading, spacing: Zoom.px(4)) {
            HStack {
              Text(entry.author).bold()
              if let note = entry.note { Text(note).foregroundStyle(.secondary) }
              Spacer()
              Text(entry.date).font(.ui(.caption)).foregroundStyle(.secondary)
            }
            if !entry.body.isEmpty { MarkdownView(text: entry.body).textSelection(.enabled) }
          }
          .padding(Zoom.px(10))
          .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: Zoom.px(8)))
        }
        if model.canComment || !model.verdicts.isEmpty { PullRequestCommentComposer(model: model) }
      }
      .padding()
    }
  }

  private struct TimelineEntry {
    let id: String
    let author: String
    let note: String?
    let body: String
    let date: String
  }

  /// Comments, review threads and commits in time order.
  private var timeline: [TimelineEntry] {
    let activity = model.activity
    var entries: [(String, TimelineEntry)] = []
    for comment in activity?["comments"]?.array ?? [] {
      let created = comment["createdAt"]?.string ?? ""
      let state = comment["reviewState"]?.string
      entries.append((created, TimelineEntry(
        id: comment["id"]?.string ?? created, author: comment["author"]?["login"]?.string ?? "ghost",
        note: state.map { "reviewed: \($0.lowercased().replacingOccurrences(of: "_", with: " "))" }
          ?? comment["path"]?.string, body: comment["body"]?.string ?? "", date: Self.date(created))))
    }
    for thread in activity?["reviewThreads"]?.array ?? [] {
      let comments = thread["comments"]?.array ?? []
      guard let first = comments.first else { continue }
      let created = first["createdAt"]?.string ?? ""
      let location = "\(thread["path"]?.string ?? "")\(thread["line"]?.number.map { ":\(Int($0))" } ?? "")"
      let resolved = thread["isResolved"]?.bool == true ? " · resolved" : ""
      entries.append((created, TimelineEntry(
        id: thread["id"]?.string ?? created, author: first["author"]?["login"]?.string ?? "ghost",
        note: "on \(location)\(resolved)",
        body: comments.map { "**\($0["author"]?["login"]?.string ?? "ghost")**: \($0["body"]?.string ?? "")" }
          .joined(separator: "\n\n"), date: Self.date(created))))
    }
    for commit in activity?["commits"]?.array ?? [] {
      let date = commit["committedDate"]?.string ?? ""
      entries.append((date, TimelineEntry(
        id: commit["oid"]?.string ?? date,
        author: (commit["authors"]?.array?.first?["login"]?.string) ?? (commit["authors"]?.array?.first?["name"]?.string) ?? "commit",
        note: "committed \(String((commit["oid"]?.string ?? "").prefix(7)))",
        body: commit["messageHeadline"]?.string ?? "", date: Self.date(date))))
    }
    return entries.sorted { $0.0 < $1.0 }.map(\.1)
  }

  private var checks: some View {
    let list = model.detail?["checks"]?.array ?? []
    return Group {
      if list.isEmpty {
        ContentUnavailableView("No checks", systemImage: "checkmark.seal")
      } else {
        List(Array(list.enumerated()), id: \.offset) { _, check in
          HStack {
            Image(systemName: Self.checkIcon(check["status"]?.string)).foregroundStyle(Self.checkColor(check["status"]?.string))
            Text(check["name"]?.string ?? "check")
            if check["required"]?.bool == true { Text("Required").font(.ui(.caption)).foregroundStyle(.secondary) }
            Spacer()
            if let description = check["description"]?.string { Text(description).font(.ui(.caption)).foregroundStyle(.secondary).lineLimit(1) }
            if let url = check["url"]?.string.flatMap(URL.init(string:)) { Link("Details", destination: url) }
          }
        }
      }
    }
  }

  static func checkIcon(_ status: String?) -> String {
    switch status {
    case "success", "passing", "passed": "checkmark.circle.fill"
    case "failure", "failing", "failed", "error": "xmark.circle.fill"
    case "skipped", "neutral", "cancelled": "minus.circle"
    case "action-required": "exclamationmark.circle.fill"
    default: "clock"
    }
  }

  static func checkColor(_ status: String?) -> Color {
    switch checkIcon(status) {
    case "checkmark.circle.fill": .green
    case "xmark.circle.fill": .red
    case "exclamationmark.circle.fill": .orange
    default: .secondary
    }
  }

  private var filesTab: some View {
    Group {
      if let files = model.files {
        VStack(spacing: 0) {
          if model.diffTruncated {
            Text("Some files could not be shown here (binary or too large).").font(.ui(.caption)).foregroundStyle(.secondary).padding(Zoom.px(6))
          }
          DiffFilesView(files: files)
        }
      } else {
        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
          .task { await model.loadDiff() }
      }
    }
  }

  private var guideTab: some View {
    let guide = model.guide?["guide"] ?? .null
    let run = model.guide?["run"] ?? .null
    return ScrollView {
      VStack(alignment: .leading, spacing: Zoom.px(14)) {
        if run["_tag"]?.string == "Running" {
          Label("Writing the review guide…", systemImage: "hourglass")
        } else if run["_tag"]?.string == "Failed" {
          Text(run["detail"]?.string ?? "The review guide failed.").foregroundStyle(.red)
        }
        if guide.isNull {
          ContentUnavailableView {
            Label("No review guide yet", systemImage: "map")
          } description: {
            Text("A guide walks through the change in a sensible reading order. Writing one runs a model turn.")
          } actions: {
            Button("Write a guide") { Task { await model.generateGuide() } }.disabled(model.busy)
          }
        } else {
          if guide["headSha"]?.string != model.guide?["currentHeadSha"]?.string {
            Text("Written for an older commit.").font(.ui(.caption)).foregroundStyle(.orange)
          }
          ForEach(Array((guide["stops"]?.array ?? []).enumerated()), id: \.offset) { index, stop in
            VStack(alignment: .leading, spacing: Zoom.px(6)) {
              Text("\(index + 1). \(stop["title"]?.string ?? "")").font(.ui(.headline))
              if let attention = stop["attention"], !attention.isNull {
                Label(attention["note"]?.string ?? "", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
              }
              MarkdownView(text: stop["summary"]?.string ?? "")
              ForEach(Array((stop["files"]?.array ?? []).enumerated()), id: \.offset) { _, file in
                Text("\(file["path"]?.string ?? "")\(file["note"]?.string.map { " — \($0)" } ?? "")")
                  .font(.ui(.callout).monospaced()).foregroundStyle(.secondary)
              }
              ForEach(Array((stop["notes"]?.array ?? []).enumerated()), id: \.offset) { _, note in
                VStack(alignment: .leading, spacing: 2) {
                  Text("\(note["path"]?.string ?? ""):\(Int(note["line"]?.number ?? 0)) · \(note["title"]?.string ?? "")").font(.ui(.callout).bold())
                  MarkdownView(text: note["body"]?.string ?? "")
                }
              }
              ForEach(Array((stop["questions"]?.array ?? []).enumerated()), id: \.offset) { _, question in
                Label(question.string ?? "", systemImage: "questionmark.circle")
              }
            }
            .padding(Zoom.px(10))
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: Zoom.px(8)))
          }
          Button("Rewrite the guide") { Task { await model.generateGuide() } }.disabled(model.busy)
        }
      }
      .padding()
    }
  }

  static func date(_ iso: String) -> String {
    guard let ms = Sidebar.parse(iso) else { return iso }
    return ClientSettings.formatDateTime(Date(timeIntervalSince1970: ms / 1000))
  }
}

struct PullRequestStateBadge: View {
  let state: String?
  let draft: Bool

  var body: some View {
    let (label, color): (String, Color) =
      draft && state == "open" ? ("Draft", .secondary)
      : state == "open" ? ("Open", .green) : state == "merged" ? ("Merged", .purple) : ("Closed", .red)
    Text(label).font(.ui(.caption).bold()).padding(.horizontal, Zoom.px(6)).padding(.vertical, 2)
      .background(color.opacity(0.18), in: Capsule()).foregroundStyle(color)
  }
}

/// The Pull requests page: the server's listing across this environment's
/// projects, plus pull requests linked to threads.
struct PullRequestsView: View {
  let model: AppModel
  let close: () -> Void
  @State private var state = "open"
  @State private var query = ""
  @State private var entries: [JSON]?
  @State private var error: String?
  @State private var opened: PullRequestRef?

  var body: some View {
    VStack(spacing: 0) {
      HStack {
        Text("Pull requests").font(.ui(.headline))
        Picker("", selection: $state) {
          Text("Open").tag("open")
          Text("Merged").tag("merged")
          Text("Closed").tag("closed")
          Text("All").tag("all")
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        TextField("Search", text: $query).textFieldStyle(.roundedBorder).frame(maxWidth: Zoom.px(220))
        Spacer()
        Button("Done", action: close).keyboardShortcut(.cancelAction)
      }
      .padding()
      Divider()
      List {
        let linked = model.allPullRequests
        if !linked.isEmpty {
          Section("Linked to threads") {
            ForEach(linked) { entry in
              HStack {
                row(title: entry.link.title, subtitle: "\(entry.link.repository)#\(entry.link.number) · \(entry.threadTitle)", state: entry.link.state, draft: false)
                Button("Thread") {
                  close()
                  model.open(threadId: entry.threadId)
                }
                Button("Details") {
                  opened = PullRequestRef(projectId: entry.projectId, host: entry.link.host, repository: entry.link.repository, number: entry.link.number)
                }
              }
              .buttonStyle(.borderless)
            }
          }
        }
        Section("On the host") {
          if let error {
            Text(error).foregroundStyle(.red).textSelection(.enabled)
          } else if let entries {
            if entries.isEmpty { Text("No pull requests.").foregroundStyle(.secondary) }
            ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
              Button {
                opened = PullRequestRef(
                  projectId: entry["projectId"]?.string ?? "", host: entry["host"]?.string ?? "",
                  repository: entry["repository"]?.string ?? "", number: Int(entry["number"]?.number ?? 0))
              } label: {
                row(
                  title: entry["title"]?.string ?? "",
                  subtitle: "\(entry["repository"]?.string ?? "")#\(Int(entry["number"]?.number ?? 0)) · \(entry["author"]?["login"]?.string ?? "") · \(entry["headBranch"]?.string ?? "")",
                  state: entry["state"]?.string, draft: entry["isDraft"]?.bool == true, checks: entry["checksState"]?.string)
              }
              .buttonStyle(.plain)
            }
          } else {
            ProgressView()
          }
        }
      }
    }
    .frame(minWidth: Zoom.px(680), minHeight: Zoom.px(480))
    .task(id: "\(state)|\(query)") { await load() }
    .sheet(item: Binding(get: { opened.map(Opened.init) }, set: { opened = $0?.ref })) { item in
      if let connection = model.viewConnection {
        PullRequestDetailView(model: PullRequestModel(ref: item.ref, connection: connection)) { opened = nil }
      }
    }
  }

  private struct Opened: Identifiable {
    let ref: PullRequestRef
    var id: String { "\(ref.host)/\(ref.repository)#\(ref.number)" }
  }

  private func row(title: String, subtitle: String, state: String?, draft: Bool, checks: String? = nil) -> some View {
    HStack {
      VStack(alignment: .leading, spacing: 2) {
        Text(title).lineLimit(1)
        Text(subtitle).font(.ui(.caption)).foregroundStyle(.secondary).lineLimit(1)
      }
      Spacer()
      if let checks {
        Image(systemName: PullRequestDetailView.checkIcon(checks)).foregroundStyle(PullRequestDetailView.checkColor(checks))
      }
      PullRequestStateBadge(state: state, draft: draft)
    }
    .contentShape(Rectangle())
  }

  private func load() async {
    // Typing settles before the host is searched.
    if !query.isEmpty { try? await Task.sleep(for: .milliseconds(300)) }
    guard !Task.isCancelled, let connection = model.viewConnection else { return }
    let projectIds = model.sections.map(\.id)
    do {
      let result = try await connection.call(
        "pullRequests.list", payload: PullRequestRef.list(projectIds: projectIds, state: state, query: query))
      guard !Task.isCancelled else { return }
      entries = result["entries"]?.array ?? []
      error = nil
    } catch {
      guard !Task.isCancelled else { return }
      self.error = PullRequestModel.message(error)
    }
  }
}

/// The comment and review box, apart so typing re-renders only this view, not the conversation.
private struct PullRequestCommentComposer: View {
  let model: PullRequestModel
  @State private var draft = ""
  @State private var verdict = "comment"

  var body: some View {
    VStack(alignment: .leading, spacing: Zoom.px(8)) {
      TextEditor(text: $draft)
        .font(.ui(.body))
        .frame(minHeight: Zoom.px(80))
        .overlay { RoundedRectangle(cornerRadius: Zoom.px(6)).stroke(.quaternary) }
      HStack {
        if !model.verdicts.isEmpty {
          Picker("Review", selection: $verdict) {
            Text("Comment only").tag("comment")
            ForEach(model.verdicts.filter { $0 != "comment" }, id: \.self) { verdict in
              Text(verdict == "approve" ? "Approve" : "Request changes").tag(verdict)
            }
          }
          .fixedSize()
        }
        Spacer()
        Button(verdict == "comment" ? "Comment" : "Submit review") {
          let text = draft
          Task {
            let done =
              verdict == "comment" && model.canComment
              ? await model.comment(text) : await model.review(verdict: verdict, body: text)
            if done { draft = "" }
          }
        }
        .disabled(model.busy || (verdict == "comment" && draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
      }
    }
  }
}

/// `T3_OPEN_PR=<projectId>|<host>|<repository>|<number>` (+ `T3_PR_TAB`)
/// opens one pull request's detail at launch, for scripted checks.
struct ScriptedPullRequest: ViewModifier {
  let model: AppModel?
  @State private var ref: PullRequestRef?

  func body(content: Content) -> some View {
    content
      .task(id: model?.phase == .live) {
        guard ref == nil, model?.phase == .live, let spec = Debug.environment["T3_OPEN_PR"] else { return }
        let parts = spec.split(separator: "|").map(String.init)
        guard parts.count == 4, let number = Int(parts[3]) else { return }
        ref = PullRequestRef(projectId: parts[0], host: parts[1], repository: parts[2], number: number)
      }
      .sheet(item: $ref) { ref in
        if let connection = model?.viewConnection {
          PullRequestDetailView(
            model: PullRequestModel(ref: ref, connection: connection),
            initialTab: PullRequestDetailView.Tab(rawValue: Debug.environment["T3_PR_TAB"] ?? "") ?? .conversation
          ) { self.ref = nil }
        }
      }
  }
}
