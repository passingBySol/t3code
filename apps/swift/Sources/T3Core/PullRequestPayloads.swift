import Foundation

/// `PullRequestRef` and the pull request RPC inputs built on it
/// (packages/contracts/src/pullRequest.ts). `t3-parity pr-payloads` prints
/// one of each so `harness/check-commands.ts` can decode them.
public struct PullRequestRef: Hashable, Identifiable, Sendable {
  public let projectId: String
  public let host: String
  public let repository: String
  public let number: Int

  public var id: Self { self }

  public init(projectId: String, host: String, repository: String, number: Int) {
    self.projectId = projectId
    self.host = host
    self.repository = repository
    self.number = number
  }

  public var payload: [String: JSON] {
    [
      "projectId": .string(projectId), "host": .string(host), "repository": .string(repository),
      "number": .number(Double(number)),
    ]
  }

  func with(_ fields: [String: JSON]) -> JSON { .object(payload.merging(fields) { _, new in new }) }

  /// `pullRequests.list`: `state` is all, open, closed or merged.
  public static func list(projectIds: [String], state: String, query: String?) -> JSON {
    var input: [String: JSON] = [
      "state": .string(state), "projectIds": .array(projectIds.prefix(100).map(JSON.string)), "limit": 100,
    ]
    let trimmed = query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if !trimmed.isEmpty { input["query"] = .string(String(trimmed.prefix(200))) }
    return .object(input)
  }

  /// `POST /api/pull-requests/diff`, one slice per cursor.
  public func diff(cursor: String?) -> JSON { with(cursor.map { ["cursor": .string($0)] } ?? [:]) }

  public func comment(_ body: String) -> JSON { with(["body": .string(body)]) }

  /// `verdict` is comment, approve or request-changes.
  public func review(verdict: String, body: String) -> JSON {
    with(["verdict": .string(verdict), "body": .string(body), "comments": []])
  }

  /// `pullRequests.runAction`; merge takes a method (merge, squash, rebase).
  public func action(_ action: String, mergeMethod: String? = nil) -> JSON {
    with(["action": .string(action)].merging(mergeMethod.map { ["mergeMethod": .string($0)] } ?? [:]) { a, _ in a })
  }

  public static var catalog: [(method: String, payload: JSON)] {
    let ref = PullRequestRef(projectId: "p1", host: "github.com", repository: "acme/app", number: 7)
    return [
      ("pullRequests.list", list(projectIds: ["p1"], state: "open", query: "fix")),
      ("pullRequests.list", list(projectIds: ["p1", "p2"], state: "all", query: nil)),
      ("pullRequests.detail", .object(ref.payload)),
      ("pullRequests.diff", ref.diff(cursor: nil)), ("pullRequests.diff", ref.diff(cursor: "c2")),
      ("pullRequests.comment", ref.comment("Looks good")),
      ("pullRequests.submitReview", ref.review(verdict: "approve", body: "")),
      ("pullRequests.submitReview", ref.review(verdict: "request-changes", body: "Please fix")),
      ("pullRequests.runAction", ref.action("merge", mergeMethod: "squash")),
      ("pullRequests.runAction", ref.action("close")),
    ]
  }
}
