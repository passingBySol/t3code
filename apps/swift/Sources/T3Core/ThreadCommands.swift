import Foundation

/// Every orchestration command the app sends, built in one place so
/// `t3-parity commands` can check each against `OrchestrationV2Command`.
/// `commandId` is added at dispatch.
public enum ThreadCommands {
  static func command(_ type: String, _ threadId: String, _ fields: [String: JSON] = [:]) -> [String: JSON] {
    var command = fields
    command["type"] = .string(type)
    command["threadId"] = .string(threadId)
    return command
  }

  static func id() -> JSON { .string(UUID().uuidString.lowercased()) }

  /// composerDispatch.ts `ComposerDispatchMode`: `auto` when idle, else the
  /// follow-up behavior or its opposite.
  public enum Delivery: String, Sendable {
    case auto, steer, queue
  }

  /// commands.ts `startThreadTurn` (no bootstrap). `activeRunId` is for servers
  /// without server-resolved delivery.
  public static func send(
    threadId: String, messageId: String, text: String, attachments: [JSON], serverResolved: Bool,
    activeRunId: String?, delivery: Delivery = .auto
  ) -> [String: JSON] {
    var fields: [String: JSON] = [
      "createdBy": "user", "creationSource": "web", "messageId": .string(messageId), "text": .string(text),
      "attachments": .array(attachments), "dispatchMode": ["type": "start_immediately"],
    ]
    if delivery == .queue, serverResolved || activeRunId != nil {
      fields["dispatchMode"] = ["type": "queue_after_active"]
    } else if serverResolved {
      fields["deliveryIntent"] = .string(delivery.rawValue)
    } else if let activeRunId {
      fields["dispatchMode"] = ["type": "steer_active", "targetRunId": .string(activeRunId)]
    }
    return command("message.dispatch", threadId, fields)
  }

  public static func implementPlan(threadId: String, planThreadId: String, planId: String, text: String)
    -> [String: JSON]
  {
    command("message.dispatch", threadId, [
      "createdBy": "user", "creationSource": "web", "messageId": id(), "text": .string(text), "attachments": [],
      "dispatchMode": ["type": "start_immediately"],
      "sourcePlanRef": ["threadId": .string(planThreadId), "planId": .string(planId)],
    ])
  }

  public static func create(
    threadId: String, projectId: String, title: String, modelSelection: JSON, runtimeMode: String,
    worktreePath: String?
  ) -> [String: JSON] {
    command("thread.create", threadId, [
      "createdBy": "user", "creationSource": "web", "projectId": .string(projectId), "title": .string(title),
      "modelSelection": modelSelection, "runtimeMode": .string(runtimeMode), "interactionMode": "default",
      "branch": .null, "worktreePath": worktreePath.map(JSON.string) ?? .null,
    ])
  }

  public static func fork(sourceThreadId: String, targetThreadId: String, runId: String?) -> [String: JSON] {
    [
      "type": "thread.fork", "createdBy": "user", "creationSource": "web",
      "sourceThreadId": .string(sourceThreadId), "targetThreadId": .string(targetThreadId),
      "sourcePoint": runId.map { ["type": "run", "runId": .string($0)] } ?? ["type": "latest_finished"],
    ]
  }

  /// commands.ts `forkThreadTo`: the finished conversation onto another provider instance or model.
  public static func forkTo(sourceThreadId: String, targetThreadId: String, modelSelection: JSON) -> [String: JSON] {
    [
      "type": "thread.fork", "createdBy": "user", "creationSource": "web",
      "sourceThreadId": .string(sourceThreadId), "targetThreadId": .string(targetThreadId),
      "sourcePoint": ["type": "latest_finished"], "modelSelection": modelSelection,
    ]
  }

  public static func stop(threadId: String, serverStops: Bool, activeRunId: String?) -> [String: JSON]? {
    if serverStops { return command("thread.stop", threadId) }
    guard let activeRunId else { return nil }
    return command("run.interrupt", threadId, ["runId": .string(activeRunId), "holdQueue": true])
  }

  public static func cancelQueued(threadId: String, runId: String) -> [String: JSON] {
    command("queued-run.cancel", threadId, ["runId": .string(runId)])
  }

  public static func editQueued(threadId: String, runId: String, text: String) -> [String: JSON] {
    command("queued-run.edit", threadId, ["runId": .string(runId), "text": .string(text)])
  }

  public static func moveQueued(threadId: String, runId: String, before: String?) -> [String: JSON] {
    command("queued-run.reorder", threadId, ["runId": .string(runId), "beforeRunId": before.map(JSON.string) ?? .null])
  }

  public static func promoteQueued(threadId: String, runId: String, targetRunId: String) -> [String: JSON] {
    command("queued-message.promote-to-steer", threadId, ["queuedRunId": .string(runId), "targetRunId": .string(targetRunId)])
  }

  public static func resumeQueue(threadId: String) -> [String: JSON] { command("queue.resume", threadId) }

  /// ChatView.tsx `onResume`: a new turn that continues the stopped run.
  public static func resume(threadId: String, runId: String) -> [String: JSON] {
    command("message.dispatch", threadId, [
      "createdBy": "user", "creationSource": "web", "messageId": id(), "text": "Continue where you left off.",
      "attachments": [], "manualContinuationOfRunId": .string(runId), "dispatchMode": ["type": "start_immediately"],
    ])
  }

  public static func rollback(threadId: String, scopeId: String, checkpointId: String, restoreFiles: Bool)
    -> [String: JSON]
  {
    command("checkpoint.rollback", threadId, [
      "scopeId": .string(scopeId), "checkpointId": .string(checkpointId), "restoreFiles": .bool(restoreFiles),
    ])
  }

  public static func askSide(threadId: String, sideThreadId: String?, messageId: String, text: String)
    -> [String: JSON]
  {
    command("thread.side-question.ask", threadId, [
      "sideThreadId": .string(sideThreadId ?? messageId), "messageId": .string(messageId), "text": .string(text),
      "anchorMessageId": .null,
    ])
  }

  public static func deleteSide(threadId: String, sideThreadId: String) -> [String: JSON] {
    command("thread.side-thread.delete", threadId, ["sideThreadId": .string(sideThreadId)])
  }

  public static func runShell(threadId: String, command shell: String) -> [String: JSON] {
    command("thread.shell-command.run", threadId, ["command": .string(shell)])
  }

  public static func setModel(threadId: String, selection: JSON) -> [String: JSON] {
    command("thread.model-selection.set", threadId, ["modelSelection": selection])
  }

  public static func setRuntimeMode(threadId: String, mode: String) -> [String: JSON] {
    command("thread.runtime-mode.set", threadId, ["runtimeMode": .string(mode)])
  }

  public static func setInteractionMode(threadId: String, mode: String) -> [String: JSON] {
    command("thread.interaction-mode.set", threadId, ["interactionMode": .string(mode)])
  }

  public static func approve(threadId: String, requestId: String, decision: String) -> [String: JSON] {
    command("runtime-request.respond", threadId, ["requestId": .string(requestId), "decision": .string(decision)])
  }

  public static func answer(threadId: String, requestId: String, answers: [String: JSON]) -> [String: JSON] {
    command("runtime-request.respond", threadId, ["requestId": .string(requestId), "answers": .object(answers)])
  }

  public static func dismiss(threadId: String, requestId: String) -> [String: JSON] {
    command("thread.user-input.dismiss", threadId, ["requestId": .string(requestId)])
  }

  /// `{host, repository, number}` from a pull/merge request URL on GitHub,
  /// GitLab (`/-/merge_requests/`), Bitbucket (`/pull-requests/`) or
  /// Forgejo/Gitea (`/pulls/`).
  public static func pullRequestKey(_ text: String) -> (host: String, repository: String, number: Int)? {
    guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)), let host = url.host?.lowercased()
    else { return nil }
    let parts = url.path.split(separator: "/").map(String.init)
    for marker in [["-", "merge_requests"], ["pull"], ["pull-requests"], ["pulls"]] {
      guard parts.count > marker.count else { continue }
      for start in 1..<(parts.count - marker.count) where Array(parts[start..<(start + marker.count)]) == marker {
        if let number = Int(parts[start + marker.count]), number > 0 {
          return (host, parts[0..<start].joined(separator: "/").lowercased(), number)
        }
      }
    }
    return nil
  }

  public static func linkPullRequest(threadId: String, url: String) -> [String: JSON]? {
    guard let key = pullRequestKey(url) else { return nil }
    return command("thread.pull-request.link", threadId, [
      "host": .string(key.host), "repository": .string(key.repository), "number": .number(Double(key.number)),
      "url": .string(url.trimmingCharacters(in: .whitespacesAndNewlines)), "source": "manual",
    ])
  }

  public static func unlinkPullRequest(threadId: String, host: String, repository: String, number: Int) -> [String: JSON] {
    command("thread.pull-request.unlink", threadId, [
      "host": .string(host), "repository": .string(repository), "number": .number(Double(number)),
    ])
  }

  /// One of each command with sample values, for schema checks.
  public static var catalog: [[String: JSON]] {
    let t = "thread-1"
    let selection: JSON = ["instanceId": "codex", "model": "gpt-5", "options": [["id": "reasoningEffort", "value": "high"]]]
    return [
      send(threadId: t, messageId: "m1", text: "hi", attachments: [], serverResolved: true, activeRunId: nil),
      send(threadId: t, messageId: "m1", text: "hi", attachments: [], serverResolved: false, activeRunId: "run-1"),
      send(
        threadId: t, messageId: "m1", text: "now", attachments: [], serverResolved: true, activeRunId: "run-1",
        delivery: .steer),
      send(
        threadId: t, messageId: "m1", text: "later", attachments: [], serverResolved: true, activeRunId: "run-1",
        delivery: .queue),
      send(
        threadId: t, messageId: "m1", text: "later", attachments: [], serverResolved: false, activeRunId: "run-1",
        delivery: .queue),
      implementPlan(threadId: t, planThreadId: t, planId: "plan-1", text: "PLEASE IMPLEMENT THIS PLAN:\nx"),
      create(threadId: t, projectId: "p1", title: "T", modelSelection: selection, runtimeMode: "full-access", worktreePath: nil),
      fork(sourceThreadId: t, targetThreadId: "t2", runId: "run-1"),
      fork(sourceThreadId: t, targetThreadId: "t2", runId: nil),
      forkTo(sourceThreadId: t, targetThreadId: "t2", modelSelection: selection),
      stop(threadId: t, serverStops: true, activeRunId: nil)!,
      stop(threadId: t, serverStops: false, activeRunId: "run-1")!,
      cancelQueued(threadId: t, runId: "run-2"), editQueued(threadId: t, runId: "run-2", text: "edit"),
      moveQueued(threadId: t, runId: "run-2", before: nil), moveQueued(threadId: t, runId: "run-2", before: "run-3"),
      promoteQueued(threadId: t, runId: "run-2", targetRunId: "run-1"), resumeQueue(threadId: t),
      resume(threadId: t, runId: "run-1"),
      rollback(threadId: t, scopeId: "s1", checkpointId: "c1", restoreFiles: true),
      askSide(threadId: t, sideThreadId: nil, messageId: "m2", text: "why?"),
      askSide(threadId: t, sideThreadId: "m2", messageId: "m3", text: "and?"),
      deleteSide(threadId: t, sideThreadId: "m2"), runShell(threadId: t, command: "ls"),
      setModel(threadId: t, selection: selection), setRuntimeMode(threadId: t, mode: "approval-required"),
      setInteractionMode(threadId: t, mode: "plan"),
      approve(threadId: t, requestId: "r1", decision: "acceptForSession"),
      answer(threadId: t, requestId: "r1", answers: ["q": "Blue", "multi": ["A", "B"]]),
      dismiss(threadId: t, requestId: "r1"),
      linkPullRequest(threadId: t, url: "https://github.com/pingdotgg/t3code/pull/123")!,
      linkPullRequest(threadId: t, url: "https://gitlab.com/group/sub/repo/-/merge_requests/7")!,
      unlinkPullRequest(threadId: t, host: "github.com", repository: "pingdotgg/t3code", number: 123),
    ]
  }
}
