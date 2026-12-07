import Foundation

/// Port of the stream fold in packages/client-runtime/src/state/threads.ts
/// (`applyItems`, `applyEventsLocked`, `applyItemLocked`).
public struct ThreadState: Sendable {
  public enum Status: String, Sendable { case empty, synchronizing, live, deleted }

  public struct History: Equatable, Sendable {
    public var historyCursor: String?
    public var hasMoreHistory = false
    public var latestLocalTurnOrdinal: Double?
    var isPartial: Bool { hasMoreHistory || historyCursor != nil }
  }

  public var projection: JSON?
  public var status: Status = .empty
  public var history = History()
  public var lastSequence: Double = 0
  public var awaitingCompletion = false

  public init() {}

  /// What the client keeps on disk: enough to show the thread and resume after `lastSequence`.
  public var cached: JSON? {
    guard let projection, status != .deleted else { return nil }
    return .object([
      "projection": projection, "lastSequence": .number(lastSequence),
      "historyCursor": history.historyCursor.map(JSON.string) ?? .null,
      "hasMoreHistory": .bool(history.hasMoreHistory),
      "latestLocalTurnOrdinal": history.latestLocalTurnOrdinal.map(JSON.number) ?? .null,
    ])
  }

  public init?(cached: JSON) {
    guard let projection = cached["projection"], !projection.isNull else { return nil }
    self.projection = projection
    lastSequence = cached["lastSequence"]?.number ?? 0
    history = History(
      historyCursor: cached["historyCursor"]?.string, hasMoreHistory: cached["hasMoreHistory"]?.bool ?? false,
      latestLocalTurnOrdinal: cached["latestLocalTurnOrdinal"]?.number)
    status = .live
  }

  public mutating func apply(items: [JSON]) {
    var events: [JSON] = []
    for item in items {
      let kind = item["kind"]?.string
      if kind == "event", item["event"]?["type"]?.string != "thread.deleted" {
        events.append(item)
        continue
      }
      applyEvents(events)
      events = []
      applyItem(item)
    }
    applyEvents(events)
  }

  mutating func applyItem(_ item: JSON) {
    switch item["kind"]?.string {
    case "synchronized":
      awaitingCompletion = false
      if projection != nil, status != .deleted { status = .live }
    case "snapshot":
      lastSequence = item["snapshotSequence"]?.number ?? 0
      guard var next = item["projection"] else { return }
      if item["turnItemsOmitLocalVisible"]?.bool == true {
        next = ThreadProjection.restoreLocalVisibleTurnItems(next)
      }
      let progressive =
        item["historyCursor"] != nil || item["hasMoreHistory"] != nil
        || item["latestLocalTurnOrdinal"] != nil
      history =
        progressive
        ? History(
          historyCursor: item["historyCursor"]?.string,
          hasMoreHistory: item["hasMoreHistory"]?.bool ?? false,
          latestLocalTurnOrdinal: item["latestLocalTurnOrdinal"]?.number)
        : History()
      projection = next
      if status != .deleted { status = awaitingCompletion ? .synchronizing : .live }
    default:
      applyEvents([item])
    }
  }

  mutating func applyEvents(_ items: [JSON]) {
    let applied = lastSequence
    var sequence = applied
    var fresh: [JSON] = []
    for item in items {
      let itemSequence = item["sequence"]?.number ?? 0
      if itemSequence <= sequence { continue }
      sequence = itemSequence
      // Events this build cannot decode still advance the cursor.
      if let event = item["event"], Self.isKnown(event) { fresh.append(event) }
    }
    if sequence == applied { return }
    lastSequence = sequence
    for event in fresh {
      if status == .deleted { return }
      if event["type"]?.string == "thread.deleted" {
        status = .deleted
        projection = nil
        return
      }
      guard let current = projection else { continue }
      let options =
        history.isPartial
        ? ThreadProjection.Options(
          partialTimeline: true, latestLocalTurnOrdinal: history.latestLocalTurnOrdinal)
        : ThreadProjection.Options()
      guard let next = ThreadProjection.apply(current, event: event, options: options) else {
        continue
      }
      if history.isPartial, event["type"]?.string == "turn-item.updated",
        let ordinal = event["payload"]?["ordinal"]?.number
      {
        if history.latestLocalTurnOrdinal == nil || ordinal > history.latestLocalTurnOrdinal! {
          history.latestLocalTurnOrdinal = ordinal
        }
      }
      projection = next
      status = awaitingCompletion ? .synchronizing : .live
    }
  }

  /// Applies one `OrchestrationV2ThreadHistoryPage` (threads.ts `loadEarlier`).
  public mutating func applyHistoryPage(_ page: JSON) {
    guard let current = projection else { return }
    projection = ThreadHistory.mergeOlder(current, olderItems: page["items"]?.array ?? [])
    history.historyCursor = page["nextCursor"]?.string
    history.hasMoreHistory = page["hasMoreHistory"]?.bool ?? false
  }

  /// Mirrors the `unknown-event` arm of OrchestrationV2ThreadStreamItem.
  static func isKnown(_ event: JSON) -> Bool {
    guard let type = event["type"]?.string, knownEventTypes.contains(type) else { return false }
    if type == "turn-item.updated" {
      return knownTurnItemTypes.contains(event["payload"]?["type"]?.string ?? "")
    }
    return true
  }

  // Generated from packages/contracts/src/orchestrationV2.ts; see scripts/gen-known-types.ts.
  public static let knownEventTypes: Set<String> = KnownTypes.events
  public static let knownTurnItemTypes: Set<String> = KnownTypes.turnItems
}
