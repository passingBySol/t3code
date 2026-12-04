import Foundation

/// Sidebar shelves, ported from apps/web/src/components/Sidebar.tsx
/// (`resolveSidebarThreadSection`, `sortSidebarV2ProjectGroups`) and
/// packages/client-runtime/src/state/{models,threadSettled,threadSort}.ts.
public struct ProjectShelves: Equatable, Sendable {
  /// The project id, or the group key when grouping.
  public let projectId: String
  public let title: String
  public var representative = ProjectRef(environment: "", projectId: "")
  public var members: [ProjectRef] = []
  public let pinned: [SidebarThread]
  /// Threads an agent is working on, when the working shelf is enabled.
  public var working: [SidebarThread] = []
  public let active: [SidebarThread]
  public let snoozed: [SidebarThread]
  public let settled: [SidebarThread]
}

/// A shell thread and the environment it lives on.
public struct SidebarThread: Equatable, Sendable {
  public let environment: String
  public let json: JSON
  public var id: String? { json.id }
}

public enum Sidebar {
  /// One environment, one section per project (no grouping).
  public static func shelves(_ snapshot: JSON, now: Date, workingShelf: Bool = false) -> [ProjectShelves] {
    let groups = (snapshot["projects"]?.array ?? []).map { project in
      let ref = ProjectRef(environment: "", projectId: project.id ?? "")
      return ProjectGroup(
        key: project.id ?? "", label: project["title"]?.string ?? "", representative: ref,
        representativeProject: project, members: [ref])
    }
    return shelves(groups: groups, environments: [("", snapshot)], now: now, workingShelf: workingShelf)
  }

  /// Every environment's projects, grouped with `ProjectGrouping`.
  public static func shelves(
    environments: [(key: String, snapshot: JSON)], groupingMode: String, preferredEnvironment: String?, now: Date,
    workingShelf: Bool, sortOrder: String = "updated_at"
  ) -> [ProjectShelves] {
    let projects = environments.flatMap { environment in
      (environment.snapshot["projects"]?.array ?? []).map { (environment: environment.key, project: $0) }
    }
    let groups = ProjectGrouping.groups(projects, mode: groupingMode, preferredEnvironment: preferredEnvironment)
    return shelves(groups: groups, environments: environments, now: now, workingShelf: workingShelf, sortOrder: sortOrder)
  }

  /// `sortOrder` is ClientSettings `sidebarProjectSortOrder`: `updated_at`
  /// (latest user message), `created_at`, or `manual`, which keeps the
  /// projection's order because this client has no project drag order yet.
  static func shelves(
    groups: [ProjectGroup], environments: [(key: String, snapshot: JSON)], now: Date, workingShelf: Bool,
    sortOrder: String = "updated_at"
  ) -> [ProjectShelves] {
    let nowMs = now.timeIntervalSince1970 * 1000
    var groupOf: [ProjectRef: String] = [:]
    for group in groups {
      for member in group.members where groupOf[member] == nil { groupOf[member] = group.key }
    }
    var byGroup: [String: [SidebarThread]] = [:]
    for environment in environments {
      // Sidebar.logic.ts `filterSidebarV2VisibleThreads`: subagents have no row.
      for thread in environment.snapshot["threads"]?.array ?? [] where isVisible(thread) {
        let ref = ProjectRef(environment: environment.key, projectId: thread["projectId"]?.string ?? "")
        if let key = groupOf[ref] { byGroup[key, default: []].append(SidebarThread(environment: environment.key, json: thread)) }
      }
    }
    let keyed = groups.map { group -> (ProjectGroup, Double) in
      let threads = byGroup[group.key] ?? []
      let project = group.representativeProject
      let byCreation = sortOrder == "created_at"
      let timestamp =
        threads.isEmpty
        ? (byCreation ? ms(project["createdAt"]) : ms(project["updatedAt"]) ?? ms(project["createdAt"])) ?? -.infinity
        : threads.map {
          byCreation
            ? ms($0.json["createdAt"]) ?? ms($0.json["updatedAt"]) ?? -.infinity
            : latestUserMessageTimestamp($0.json)
        }.max()!
      return (group, timestamp)
    }
    let sorted = sortOrder == "manual" ? keyed : keyed.sorted { left, right in
      if left.1 != right.1 { return left.1 > right.1 }
      let byTitle = compare(left.0.label, right.0.label)
      if byTitle != .orderedSame { return byTitle == .orderedAscending }
      return compare(left.0.key, right.0.key) == .orderedAscending
    }

    return sorted.map { group, _ in
      var pinned: [SidebarThread] = [], active: [SidebarThread] = [], working: [SidebarThread] = []
      var snoozed: [SidebarThread] = [], settled: [SidebarThread] = []
      for entry in byGroup[group.key] ?? [] {
        let thread = entry.json
        if effectiveSnoozed(thread, nowMs: nowMs) {
          snoozed.append(entry)
        } else if thread["settledOverride"]?.string == "settled" {
          settled.append(entry)
        } else if present(thread["pinnedAt"]) {
          pinned.append(entry)
        } else if workingShelf, isWorking(thread) {
          working.append(entry)
        } else {
          active.append(entry)
        }
      }
      var shelves = ProjectShelves(
        projectId: group.key,
        title: group.label,
        representative: group.representative,
        members: group.members,
        pinned: sortPinned(pinned),
        active: workingShelf ? sortByReturn(active) : sortActive(active),
        snoozed: snoozed.sorted {
          (ms($0.json["snoozedUntil"]) ?? .nan) < (ms($1.json["snoozedUntil"]) ?? .nan)
        },
        settled: sortSettled(settled))
      shelves.working = sortBySend(working)
      return shelves
    }
  }

  // MARK: - Snooze (threadSettled.ts)

  static func effectiveSnoozed(_ thread: JSON, nowMs: Double) -> Bool {
    guard let wake = ms(thread["snoozedUntil"]), wake > nowMs else { return false }
    return !raisedHandWhileSnoozed(thread)
  }

  static func raisedHandWhileSnoozed(_ thread: JSON) -> Bool {
    let request = thread["pendingRuntimeRequest"] ?? .null
    if !request.isNull {
      let kind = request["kind"]?.string
      if kind != "user_input", kind != "auth_refresh" { return true }  // hasPendingApprovals
      let status = runtimeStatus(thread)
      let working = status == "preparing" || status == "starting" || status == "running"
      if request["blocking"]?.bool != false || !working { return true }  // hasPendingUserInput
    }
    guard let failedAt = failureEdge(thread) else { return false }
    guard let snoozedAt = ms(thread["snoozedAt"]) else { return true }
    guard let failed = failedAt, let failedMs = parse(failed) else { return false }
    return failedMs > snoozedAt
  }

  /// `nil` when the runtime has not failed; `.some(nil)` when it failed at an unknown time.
  static func failureEdge(_ thread: JSON) -> String?? {
    let status = runtimeStatus(thread)
    guard status == "error" || status == "failed" else { return nil }
    if latestRunStatus(thread) == "failed", let completed = latestRunCompletedAt(thread) {
      return .some(completed)
    }
    return .some(thread["updatedAt"]?.string)
  }

  /// `shellRuntime(thread)?.status` in models.ts.
  static func runtimeStatus(_ thread: JSON) -> String? {
    let tasks = thread["pendingBackgroundTasks"]?.array ?? []
    let parkAtIdle =
      tasks.contains { ["subagent", "monitor", "background_task"].contains($0["kind"]?.string ?? "") }
      && thread["status"]?.string != "failed"
    if !present(thread["latestRunId"]), !present(thread["activeProviderThreadId"]), !parkAtIdle {
      return nil
    }
    if parkAtIdle { return "idle" }
    return thread["activityRunStatus"]?.string ?? thread["status"]?.string
  }

  public static func latestRunStatus(_ thread: JSON) -> String? {
    guard present(thread["latestRunId"]) else { return nil }
    let status = thread["status"]?.string
    return status == "idle" ? "completed" : status
  }

  static let terminal: Set<String> = ["completed", "interrupted", "failed", "cancelled", "rolled_back"]

  public static func latestRunCompletedAt(_ thread: JSON) -> String? {
    guard present(thread["latestRunId"]) else { return nil }
    guard let completed = thread["latestRunCompletedAt"] else {
      let status = thread["status"]?.string ?? ""
      return status == "idle" || terminal.contains(status) ? thread["updatedAt"]?.string : nil
    }
    return completed.string
  }

  public static func isVisible(_ thread: JSON) -> Bool {
    (thread["archivedAt"] ?? .null).isNull && thread["lineage"]?["relationshipToParent"]?.string != "subagent"
  }

  /// Subagent threads under each parent, for the parent row's badge.
  public static func subagentCounts(_ snapshot: JSON) -> [String: Int] {
    var counts: [String: Int] = [:]
    for thread in snapshot["threads"]?.array ?? []
    where thread["lineage"]?["relationshipToParent"]?.string == "subagent" {
      if let parent = thread["lineage"]?["parentThreadId"]?.string { counts[parent, default: 0] += 1 }
    }
    return counts
  }

  // MARK: - Status (apps/web Sidebar.logic.ts)

  static let activeRunStatuses: Set<String> = ["preparing", "queued", "starting", "running", "waiting"]

  /// presentThreadShell `hasPendingApprovals`.
  static func hasPendingApprovals(_ thread: JSON) -> Bool {
    let request = thread["pendingRuntimeRequest"] ?? .null
    guard !request.isNull else { return false }
    let kind = request["kind"]?.string
    return kind != "user_input" && kind != "auth_refresh"
  }

  /// presentThreadShell `hasPendingUserInput`.
  static func hasPendingUserInput(_ thread: JSON) -> Bool {
    let request = thread["pendingRuntimeRequest"] ?? .null
    guard !request.isNull, request["kind"]?.string == "user_input" else { return false }
    let runtime = runtimeStatus(thread)
    let working = runtime == "preparing" || runtime == "starting" || runtime == "running"
    return request["blocking"]?.bool != false || !working
  }

  /// threadInbox.ts `isThreadWorking`.
  public static func isWorking(_ thread: JSON) -> Bool {
    if hasPendingApprovals(thread) || hasPendingUserInput(thread) { return false }
    let runtime = runtimeStatus(thread)
    if !(runtime.map(activeRunStatuses.contains) ?? false), runtime != "idle" { return false }
    let runSettled =
      present(thread["latestRunId"]) && !activeRunStatuses.contains(latestRunStatus(thread) ?? "")
      && thread["activeRunId"]?.string != thread["latestRunId"]?.string
    return !(thread["interactionMode"]?.string == "plan" && thread["hasActionableProposedPlan"]?.bool == true && runSettled)
  }

  static func newestFirst(_ threads: [SidebarThread], _ timestamp: (JSON) -> Double) -> [SidebarThread] {
    threads.map { ($0, timestamp($0.json)) }.sorted { left, right in
      if left.1 != right.1 { return left.1 > right.1 }
      return compare(left.0.id, right.0.id) == .orderedAscending
    }.map(\.0)
  }

  /// threadInbox.ts `sortWorkingThreadsBySend`.
  static func sortBySend(_ threads: [SidebarThread]) -> [SidebarThread] {
    newestFirst(threads) { thread in
      let sent: Double? =
        thread["latestUserAuthoredMessageAt"] == nil
        ? (present(thread["latestRunId"]) ? ms(thread["latestRunRequestedAt"]) : nil)
        : ms(thread["latestUserAuthoredMessageAt"])
      return max(ms(thread["createdAt"]) ?? 0, sent ?? 0)
    }
  }

  /// threadInbox.ts `sortInboxThreadsByReturn` (no locally observed returns).
  static func sortByReturn(_ threads: [SidebarThread]) -> [SidebarThread] {
    newestFirst(threads) { thread in
      let run = present(thread["latestRunId"])
      return [
        ms(thread["createdAt"]), ms(thread["unsettledAt"]),
        run ? ms(thread["latestRunRequestedAt"]) : nil,
        latestRunCompletedAt(thread).flatMap(parse),
      ].map { $0 ?? 0 }.max() ?? 0
    }
  }

  /// `resolveSidebarThreadStatus` on `presentThreadShell(thread)`.
  public static func status(_ thread: JSON) -> String {
    let request = thread["pendingRuntimeRequest"] ?? .null
    let runtime = runtimeStatus(thread)
    if !request.isNull {
      let kind = request["kind"]?.string
      if kind != "user_input", kind != "auth_refresh" { return "approval" }
      let working = runtime == "preparing" || runtime == "starting" || runtime == "running"
      if kind == "user_input", request["blocking"]?.bool != false || !working { return "input" }
    }
    if runtime == "running", thread["blockedOnThreadWait"]?.bool == true { return "waiting" }
    if let runtime, ["preparing", "queued", "starting", "running", "waiting"].contains(runtime) { return "working" }
    if runtime == "idle" { return "waiting" }
    if runtime == "failed" { return thread["lastErrorClass"]?.string == "usage_limit" ? "limited" : "failed" }
    return "ready"
  }

  /// `hasUnseenCompletion`: the latest run finished after the last visit.
  public static func isUnread(_ thread: JSON) -> Bool {
    guard let completed = latestRunCompletedAt(thread), let completedMs = parse(completed) else { return false }
    guard let visited = thread["lastVisitedAt"]?.string, !visited.isEmpty else { return false }
    guard let visitedMs = parse(visited) else { return true }
    return completedMs > visitedMs
  }

  // MARK: - Sorting (threadSort.ts)

  static func latestUserMessageTimestamp(_ thread: JSON) -> Double {
    if let value = ms(thread["latestUserMessageAt"]) { return value }
    return ms(thread["updatedAt"]) ?? ms(thread["createdAt"]) ?? -.infinity
  }

  static func sortPinned(_ threads: [SidebarThread]) -> [SidebarThread] {
    let keyed = threads.filter { present($0.json["pinOrderKey"]) }.sorted { left, right in
      let (a, b) = (left.json["pinOrderKey"]!.string!, right.json["pinOrderKey"]!.string!)
      if a != b { return a.utf16.lexicographicallyPrecedes(b.utf16) }
      return compare(left.id, right.id) == .orderedAscending
    }
    let keyless = threads.filter { !present($0.json["pinOrderKey"]) }.sorted { left, right in
      let (a, b) = (ms(left.json["createdAt"]) ?? 0, ms(right.json["createdAt"]) ?? 0)
      if a != b { return a > b }
      return compare(left.id, right.id) == .orderedAscending
    }
    return keyed + keyless
  }

  static func sortActive(_ threads: [SidebarThread]) -> [SidebarThread] {
    func anchor(_ thread: JSON) -> Double {
      max(ms(thread["createdAt"]) ?? 0, ms(thread["unsettledAt"]) ?? 0)
    }
    return threads.sorted { left, right in
      let leftKey = present(left.json["activeOrderKey"]) ? left.json["activeOrderKey"]?.string : nil
      let rightKey = present(right.json["activeOrderKey"]) ? right.json["activeOrderKey"]?.string : nil
      if leftKey == nil, rightKey != nil { return true }
      if leftKey != nil, rightKey == nil { return false }
      if let a = leftKey, let b = rightKey, a != b { return a.utf16.lexicographicallyPrecedes(b.utf16) }
      if leftKey == nil {
        let (a, b) = (anchor(left.json), anchor(right.json))
        if a != b { return a > b }
      }
      return compare(left.id, right.id) == .orderedAscending
    }
  }

  static func sortSettled(_ threads: [SidebarThread]) -> [SidebarThread] {
    func timestamp(_ thread: JSON) -> Double {
      if let settled = ms(thread["settledAt"]) { return settled }
      var latest: Double?
      let candidates: [String?] = [
        thread["latestUserMessageAt"]?.string,
        present(thread["latestRunId"]) ? thread["latestRunRequestedAt"]?.string : nil,
        present(thread["latestRunId"]) ? thread["latestRunStartedAt"]?.string : nil,
        latestRunCompletedAt(thread),
      ]
      for candidate in candidates {
        if let value = candidate.flatMap(parse), value > (latest ?? -.infinity) { latest = value }
      }
      return latest ?? ms(thread["updatedAt"]) ?? 0
    }
    return threads.map { ($0, timestamp($0.json)) }.sorted { left, right in
      if left.1 != right.1 { return left.1 > right.1 }
      return compare(left.0.id, right.0.id) == .orderedAscending
    }.map(\.0)
  }

  // MARK: - Helpers

  static func present(_ value: JSON?) -> Bool { value != nil && value != .null }

  static func compare(_ left: String?, _ right: String?) -> ComparisonResult {
    ThreadProjection.localeCompare(left ?? "", right ?? "")
  }

  static func ms(_ value: JSON?) -> Double? { value?.string.flatMap(parse) }

  nonisolated(unsafe) static let fractional: ISO8601DateFormatter = {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter
  }()
  nonisolated(unsafe) static let whole = ISO8601DateFormatter()

  /// The shell re-sends the same timestamps on every update, and the sidebar
  /// re-sorts on every update; formatter parsing was the sort's main cost.
  nonisolated(unsafe) static var parsed: [String: Double?] = [:]
  static let parsedLock = NSLock()

  public static func parse(_ text: String) -> Double? {
    if let hit = parsedLock.withLock({ parsed[text] }) { return hit }
    let value = (fractional.date(from: text) ?? whole.date(from: text))
      .map { $0.timeIntervalSince1970 * 1000 }
    parsedLock.withLock {
      if parsed.count > 50_000 { parsed.removeAll(keepingCapacity: true) }
      parsed[text] = value
    }
    return value
  }
}
