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
  /// streaming stays open, as on the web.
  static func build(_ rows: [TranscriptRow], activeRunId: String?) -> [TimelineItem] {
    var runRows: [String: [TranscriptRow]] = [:]
    for row in rows { if let run = row.runId { runRows[run, default: []].append(row) } }
    var hiddenIds = Set<String>()
    var folds: [String: Fold] = [:]
    for (run, group) in runRows where run != activeRunId && !group.contains(where: \.streaming) {
      let terminal = group.last { $0.kind == .assistant }?.id
      let hidden = group.filter { row in
        row.id != terminal && row.checkpointId == nil
          && [.assistant, .reasoning, .tool, .notice, .todo, .subagent].contains(row.kind)
      }
      guard !hidden.isEmpty else { continue }
      hidden.forEach { hiddenIds.insert($0.id) }
      folds[run] = Fold(label: label(group), hidden: hidden)
    }
    var items: [TimelineItem] = []
    items.reserveCapacity(rows.count)
    var emitted = Set<String>()
    for row in rows {
      guard hiddenIds.contains(row.id) else {
        items.append(TimelineItem(id: row.id, row: row, fold: nil))
        continue
      }
      if let run = row.runId, emitted.insert(run).inserted, let fold = folds[run] {
        items.append(TimelineItem(id: "fold:\(run)", row: nil, fold: fold))
      }
    }
    return items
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

/// A subagent the thread started (`projection.subagents`), for the lineage section.
struct SubagentSummary: Identifiable, Equatable {
  let id: String
  let title: String
  let status: String
  let childThreadId: String?

  var finished: Bool { ["completed", "failed", "cancelled", "interrupted", "idle"].contains(status) }

  static func from(_ projection: JSON) -> [SubagentSummary] {
    (projection["subagents"]?.array ?? []).compactMap { agent in
      guard let id = agent.id else { return nil }
      let prompt = agent["prompt"]?.string ?? "Subagent"
      return SubagentSummary(
        id: id, title: agent["title"]?.string ?? String(prompt.prefix(80)), status: agent["status"]?.string ?? "",
        childThreadId: agent["childThreadId"]?.string)
    }
  }
}
