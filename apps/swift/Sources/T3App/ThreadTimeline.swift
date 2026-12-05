import Foundation
import T3Core

/// One transcript entry: a row, or a finished turn's folded work
/// (MessagesTimeline.logic.ts `deriveTurnFolds`, simplified).
struct TimelineItem: Identifiable, Equatable {
  let id: String
  let row: TranscriptRow?
  let fold: Fold?

  struct Fold: Equatable {
    let label: String
    let hidden: [TranscriptRow]
  }

  /// A finished run keeps its prompt, final answer, plans, errors and
  /// checkpoints in view; everything else folds. A run still working or
  /// streaming stays open, as does one the user stopped, as on the web.
  ///
  /// Each fold sits right under the prompt that started its response. A row
  /// can belong to a later run than its place suggests (resuming a subagent
  /// moves its item to the resuming run), so it folds with the response it
  /// sits in, not above the later prompt.
  static func build(_ rows: [TranscriptRow], activeRunId: String?) -> [TimelineItem] {
    var promptIndex: [String: Int] = [:]
    var interrupted = Set<String>()
    for (index, row) in rows.enumerated() {
      if startsResponse(row), let run = row.runId, promptIndex[run] == nil { promptIndex[run] = index }
      if row.isInterruption, let run = row.runId { interrupted.insert(run) }
    }
    var groups: [String: (rows: [TranscriptRow], anchor: String)] = [:]
    var order: [String] = []
    var responseRun: String?
    var pendingAnchor: String?
    for (index, row) in rows.enumerated() {
      if startsResponse(row) {
        responseRun = row.runId
        pendingAnchor = rows.indices.contains(index + 1) ? rows[index + 1].id : nil
        continue
      }
      guard let own = row.runId, foldable.contains(row.kind) || row.kind == .plan || row.kind == .error else { continue }
      let run = (promptIndex[own] ?? -1) > index ? responseRun ?? own : own
      if groups[run] == nil {
        groups[run] = ([], pendingAnchor ?? row.id)
        order.append(run)
        pendingAnchor = nil
      }
      groups[run]?.rows.append(row)
    }
    var hiddenIds = Set<String>()
    var foldsByAnchor: [String: (run: String, fold: Fold)] = [:]
    for run in order {
      guard let group = groups[run], run != activeRunId, !interrupted.contains(run),
        !group.rows.contains(where: \.streaming)
      else { continue }
      let terminal = group.rows.last { $0.kind == .assistant }?.id
      let hidden = group.rows.filter { row in
        row.id != terminal && row.checkpointId == nil && foldable.contains(row.kind)
      }
      guard !hidden.isEmpty else { continue }
      hidden.forEach { hiddenIds.insert($0.id) }
      foldsByAnchor[group.anchor] = (run, Fold(label: label(group.rows), hidden: hidden))
    }
    var items: [TimelineItem] = []
    items.reserveCapacity(rows.count)
    for row in rows {
      if let (run, fold) = foldsByAnchor[row.id] {
        items.append(TimelineItem(id: "fold:\(run)", row: nil, fold: fold))
      }
      if !hiddenIds.contains(row.id) { items.append(TimelineItem(id: row.id, row: row, fold: nil)) }
    }
    return items
  }

  private static let foldable: Set<TranscriptRow.Kind> = [.assistant, .reasoning, .tool, .notice, .todo, .subagent]

  /// MessagesTimeline.logic.ts `timelineEntryStartsResponse`: a prompt that
  /// is not a steer.
  private static func startsResponse(_ row: TranscriptRow) -> Bool {
    row.kind == .user && row.inputIntent != "steer" && row.inputIntent != "promoted_queued_to_steer"
  }

  private static func label(_ group: [TranscriptRow]) -> String {
    let start = group.compactMap { $0.startedAt.flatMap(Sidebar.parse) }.min()
    let end = group.compactMap { $0.endedAt.flatMap(Sidebar.parse) }.max()
    guard let start, let end, end >= start else { return "Worked" }
    return "Worked for \(duration(end - start))"
  }

  /// packages/shared/src/orchestrationTiming.ts `formatDuration`.
  static func duration(_ ms: Double) -> String {
    if ms < 1_000 { return "\(max(1, Int(ms.rounded())))ms" }
    if ms < 10_000 {
      let tenths = (ms / 100).rounded() / 10
      return tenths >= 10 ? "10s" : String(format: "%.1fs", tenths)
    }
    let total = Int((ms / 1_000).rounded())
    if total < 60 { return "\(total)s" }
    let (hours, minutes, seconds) = (total / 3_600, total % 3_600 / 60, total % 60)
    return [hours > 0 ? "\(hours)h" : nil, minutes > 0 ? "\(minutes)m" : nil, seconds > 0 ? "\(seconds)s" : nil]
      .compactMap { $0 }.joined(separator: " ")
  }
}

/// A subagent the thread started (`projection.subagents`), for the lineage
/// section and the live status of its transcript row.
struct SubagentSummary: Identifiable, Equatable {
  let id: String
  let title: String
  let status: String
  let childThreadId: String?
  var startedAt: Double?
  var completedAt: Double?

  static func from(_ projection: JSON) -> [SubagentSummary] {
    (projection["subagents"]?.array ?? []).compactMap { agent in
      guard let id = agent.id else { return nil }
      let prompt = agent["prompt"]?.string ?? "Subagent"
      return SubagentSummary(
        id: id, title: agent["title"]?.string ?? String(prompt.prefix(80)), status: agent["status"]?.string ?? "",
        childThreadId: agent["childThreadId"]?.string, startedAt: agent["startedAt"]?.string.flatMap(Sidebar.parse),
        completedAt: agent["completedAt"]?.string.flatMap(Sidebar.parse))
    }
  }

  /// threadRelationships.ts subagent edge status: the child thread's live
  /// run, else its own status once it has run and this agent settled.
  func lineageStatus(child: JSON?) -> String {
    let status =
      child?["activityRunStatus"]?.string
      ?? (child?["latestRunId"]?.string != nil && !TranscriptRow.Agent.live(self.status)
        ? child?["status"]?.string : nil) ?? self.status
    return status == "rolled_back" ? "interrupted" : status
  }

  /// ThreadRelationshipsControl.tsx: these statuses list under "Previous agents".
  static func finished(_ status: String) -> Bool {
    ["completed", "failed", "error", "cancelled", "interrupted", "idle"].contains(status)
  }
}

extension TranscriptRow {
  struct Agent: Equatable {
    let subagentId: String?
    let providerTurnId: String?
    let driver: String
    var status: String
    var startedAt: Double?
    var completedAt: Double?

    init(_ item: JSON) {
      subagentId = item["subagentId"]?.string
      providerTurnId = item["providerTurnId"]?.string
      driver = item["driver"]?.string ?? ""
      status = item["status"]?.string ?? ""
      startedAt = item["startedAt"]?.string.flatMap(Sidebar.parse)
      completedAt = item["completedAt"]?.string.flatMap(Sidebar.parse)
    }

    /// contracts `isOrchestrationV2WorkActive`.
    static func live(_ status: String) -> Bool { ["pending", "running", "waiting"].contains(status) }
  }

  /// MessagesTimeline.logic.ts: consecutive subagents of one provider turn
  /// share a group row, each with its live state from `projection.subagents`.
  /// The active run's consecutive thoughts become one "Thinking" row showing
  /// the latest, as the web's live activity row does, under the first
  /// thought's id so the row updates in place.
  static func grouped(_ rows: [TranscriptRow], agents: [SubagentSummary], activeRunId: String?) -> [TranscriptRow] {
    let live = Dictionary(agents.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    var result: [TranscriptRow] = []
    result.reserveCapacity(rows.count)
    for var row in rows {
      if var agent = row.agent, let id = agent.subagentId, let state = live[id] {
        agent.status = state.status
        agent.startedAt = state.startedAt ?? agent.startedAt
        agent.completedAt = state.completedAt ?? agent.completedAt
        row.agent = agent
        // The transcript re-renders a row when its revision changes.
        var hasher = Hasher()
        hasher.combine(row.revision)
        hasher.combine(state.status)
        hasher.combine(agent.startedAt)
        hasher.combine(agent.completedAt)
        row.revision = hasher.finalize()
      }
      guard var previous = result.last, previous.kind == row.kind, previous.runId == row.runId else {
        result.append(row)
        continue
      }
      if row.kind == .subagent, previous.agent?.providerTurnId == row.agent?.providerTurnId {
        if previous.members.isEmpty { previous.members = [previous] }
        previous.members.append(row)
        var hasher = Hasher()
        previous.members.forEach { hasher.combine($0.revision) }
        previous.revision = hasher.finalize()
        result[result.count - 1] = previous
      } else if row.kind == .reasoning, row.runId != nil, row.runId == activeRunId {
        var hasher = Hasher()
        hasher.combine(previous.revision)
        hasher.combine(row.revision)
        (row.id, row.startedAt, row.revision) = (previous.id, previous.startedAt, hasher.finalize())
        result[result.count - 1] = row
      } else {
        result.append(row)
      }
    }
    return result
  }
}
