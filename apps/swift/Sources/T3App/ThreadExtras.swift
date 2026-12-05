import Foundation
import T3Core

/// Thread state the transcript's actions need beyond its rows: where "Edit
/// from here" may rewind to, whether a stopped run can resume, and the
/// read-only footer of a provider's subagent thread.
struct ThreadExtras: Equatable {
  struct CheckpointRef: Equatable {
    let id: String
    let scopeId: String
  }

  struct RunTiming: Equatable {
    let status: String
    let startedAt: Double?
    let completedAt: Double?
  }

  /// User row id → the turn count a rewind returns to.
  var revertTargets: [String: Int] = [:]
  /// Turn count → the ready checkpoint that restores it (session-logic.ts `findRevertCheckpoint`).
  var revertCheckpoints: [Int: CheckpointRef] = [:]
  /// The latest run, when the user stopped it (ChatView.tsx `resumableRunId`).
  var resumableRunId: String?
  var hasHeldQueue = false
  /// Started by another thread's agent: the transcript opens with "Subagent of".
  var isSubagent = false
  /// contracts `isProviderNativeSubagentThread`: it takes no messages.
  var isProviderSubagent = false
  var latestRun: RunTiming?

  init() {}

  init(_ projection: JSON, rows: [TranscriptRow], hasMoreHistory: Bool) {
    let array = { (key: String) in projection[key]?.array ?? [] }
    let thread = projection["thread"] ?? .null
    let runs = array("runs")
    let checkpoints = array("checkpoints")
    isSubagent = thread["lineage"]?["relationshipToParent"]?.string == "subagent"
    isProviderSubagent = isSubagent && thread["creationSource"]?.string == "provider"
    hasHeldQueue = runs.contains { $0["status"]?.string == "queued" && $0["queueHeld"]?.bool == true }
    let latest = Self.latestExecutedRun(runs)
    // A provider's subagent has no runs of its own; its root node carries the status.
    let rootNode = array("nodes").first { ($0["parentNodeId"] ?? .null).isNull }
    latestRun = (latest ?? (isProviderSubagent ? rootNode : nil)).map {
      RunTiming(
        status: $0["status"]?.string ?? "", startedAt: $0["startedAt"]?.string.flatMap(Sidebar.parse),
        completedAt: $0["completedAt"]?.string.flatMap(Sidebar.parse))
    }
    if latest?["status"]?.string == "interrupted" { resumableRunId = latest?.id }

    let available = Self.availableRevertTurnCounts(projection)
    guard !available.isEmpty else { return }
    var readyTurnCountByRun: [String: Int] = [:]
    for checkpoint in checkpoints where checkpoint["status"]?.string == "ready" {
      if let run = checkpoint["runId"]?.string, let ordinal = checkpoint["appRunOrdinal"]?.number {
        readyTurnCountByRun[run] = Int(ordinal)
      }
    }
    let active = runs.last { ["preparing", "starting", "running", "waiting"].contains($0["status"]?.string ?? "") }
    let unsettledRunId = active?.id ?? (latest?["completedAt"]?.string == nil ? latest?.id : nil)
    let threadStartReady = !hasMoreHistory && Self.revertCheckpoint(checkpoints, turnCount: 0) != nil
    // session-logic.ts `deriveRevertTurnCountByUserMessageId`: a prompt rewinds
    // to the checkpoint its previous visible run left.
    var targetByRun: [String: Int?] = [:]
    var previousRun: String?
    for row in array("visibleTurnItems") where row["visibility"]?.string != "inherited" {
      guard let item = row["item"], let run = item["runId"]?.string,
        ["user_message", "assistant_message", "notification"].contains(item["type"]?.string ?? "")
      else { continue }
      if targetByRun[run] == nil {
        targetByRun.updateValue(previousRun.map { readyTurnCountByRun[$0] } ?? (threadStartReady ? 0 : nil), forKey: run)
        previousRun = run
      }
      guard item["type"]?.string == "user_message", run != unsettledRunId,
        ["turn_start", "queued_turn"].contains(item["inputIntent"]?.string ?? ""),
        let id = item.id, let target = targetByRun[run] ?? nil, available.contains(target),
        let checkpoint = Self.revertCheckpoint(checkpoints, turnCount: target)
      else { continue }
      revertTargets[id] = target
      revertCheckpoints[target] = checkpoint
    }
  }

  /// ChatView.tsx `availableRevertTurnCounts`: turns the provider's own
  /// conversation can return to, so the chat and the agent stay in step.
  private static func availableRevertTurnCounts(_ projection: JSON) -> Set<Int> {
    let thread = projection["thread"] ?? .null
    guard
      let providerThread = projection["providerThreads"]?.array?.first(where: {
        $0.id != nil && $0.id == thread["activeProviderThreadId"]?.string
      }),
      !(providerThread["providerSessionId"] ?? .null).isNull,
      providerThread["providerInstanceId"] == thread["modelSelection"]?["instanceId"]
    else { return [] }
    var available: Set<Int> = [0]
    let attempts = Dictionary(
      (projection["attempts"]?.array ?? []).compactMap { attempt in attempt.id.map { ($0, attempt) } },
      uniquingKeysWith: { _, last in last })
    var turnsById: [String: JSON] = [:]
    var latestTurnByAttempt: [String: JSON] = [:]
    for turn in projection["providerTurns"]?.array ?? [] {
      if let id = turn.id { turnsById[id] = turn }
      guard let attempt = turn["runAttemptId"]?.string else { continue }
      if let latest = latestTurnByAttempt[attempt], (latest["ordinal"]?.number ?? 0) >= (turn["ordinal"]?.number ?? 0) {
        continue
      }
      latestTurnByAttempt[attempt] = turn
    }
    for run in projection["runs"]?.array ?? [] {
      guard let attemptId = run["activeAttemptId"]?.string, let ordinal = run["ordinal"]?.number else { continue }
      let turn = latestTurnByAttempt[attemptId] ?? attempts[attemptId]?["providerTurnId"]?.string.flatMap { turnsById[$0] }
      if turn?["providerThreadId"]?.string == providerThread.id { available.insert(Int(ordinal)) }
    }
    return available
  }

  private static func revertCheckpoint(_ checkpoints: [JSON], turnCount: Int) -> CheckpointRef? {
    let match = checkpoints.last { checkpoint in
      guard checkpoint["status"]?.string == "ready" else { return false }
      if turnCount == 0 {
        return checkpoint["ordinalWithinScope"]?.number == 0 && (checkpoint["appRunOrdinal"] ?? .null).isNull
      }
      return checkpoint["appRunOrdinal"]?.number == Double(turnCount)
    }
    guard let match, let id = match.id, let scope = match["scopeId"]?.string else { return nil }
    return CheckpointRef(id: id, scopeId: scope)
  }

  /// orchestrationV2ThreadError.ts `latestExecutedRun`: by end time, unfinished last.
  private static func latestExecutedRun(_ runs: [JSON]) -> JSON? {
    let end = { (run: JSON) in run["completedAt"]?.string.flatMap(Sidebar.parse) ?? .infinity }
    var latest: JSON?
    for run in runs {
      let status = run["status"]?.string
      if status == "queued" || (status == "cancelled" && (run["startedAt"] ?? .null).isNull) { continue }
      guard let current = latest else {
        latest = run
        continue
      }
      let (mine, theirs) = (end(run), end(current))
      if mine == theirs ? (run["ordinal"]?.number ?? 0) > (current["ordinal"]?.number ?? 0) : mine > theirs {
        latest = run
      }
    }
    return latest
  }
}

extension ThreadModel {
  /// ChatView.tsx `onRevertToTurnCount`: rolls the thread back to before
  /// `row`, then hands its prompt back to the composer.
  func rewind(to row: TranscriptRow, restoreFiles: Bool) async {
    guard !running, let target = extras.revertTargets[row.id], let checkpoint = extras.revertCheckpoints[target]
    else { return }
    do {
      try await call(
        ThreadCommands.rollback(
          threadId: threadId, scopeId: checkpoint.scopeId, checkpointId: checkpoint.id, restoreFiles: restoreFiles))
      error = nil
    } catch {
      self.error = "\(error)"
      return
    }
    let prompt = row.body.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !prompt.isEmpty else { return }
    NotificationCenter.default.post(name: .composerInsert, object: nil, userInfo: ["threadId": threadId, "text": prompt])
  }

  /// ChatView.tsx `onResume`: continues the stopped run, then releases a held queue.
  func resume() async {
    guard !running else { return }
    if let run = extras.resumableRunId {
      do {
        try await call(ThreadCommands.resume(threadId: threadId, runId: run))
        error = nil
      } catch {
        self.error = "\(error)"
        return
      }
    }
    if extras.hasHeldQueue { await resumeQueue() }
  }
}
