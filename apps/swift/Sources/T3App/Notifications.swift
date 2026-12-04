import AppKit
import T3Core
import UserNotifications

/// apps/web/src/components/ThreadNotificationCoordinator.tsx: notify when a
/// thread needs attention or completes, unless it is already in front of you.
@MainActor
final class ThreadNotifier: NSObject, UNUserNotificationCenterDelegate {
  private struct Seen {
    let attention: String?
    let completion: Double?
  }

  private var previous: [String: Seen]?
  private var authorized = false
  private let open: (String) -> Void
  /// Notifications need a bundled app; a bare `swift run` binary has no bundle id.
  private let center: UNUserNotificationCenter? =
    Bundle.main.bundleIdentifier == nil ? nil : UNUserNotificationCenter.current()

  init(open: @escaping (String) -> Void) {
    self.open = open
    super.init()
    center?.delegate = self
    center?.requestAuthorization(options: [.alert, .sound, .badge]) { [weak self] granted, error in
      Debug.trace("notifications granted \(granted) \(error.map { "\($0)" } ?? "")")
      Task { @MainActor in self?.authorized = granted }
    }
  }

  func observe(_ threads: [JSON], openThreadId: String?) {
    var next: [String: Seen] = [:]
    var pending = 0
    for thread in threads {
      guard let id = thread.id, thread["lineage"]?["relationshipToParent"]?.string != "subagent" else { continue }
      var status = Sidebar.status(thread)
      let runStatus = Sidebar.latestRunStatus(thread)
      if status == "ready", runStatus == "failed" { status = "failed" }
      let attention =
        ["input", "approval", "failed", "limited"].contains(status)
        ? "\(thread["latestRunId"]?.string ?? ""):\(status)" : nil
      if attention != nil { pending += 1 }
      let prior = previous?[id]
      let completedAt = Sidebar.latestRunCompletedAt(thread).flatMap(Sidebar.parse)
      let completion = status == "ready" && runStatus == "completed" ? completedAt : prior?.completion
      next[id] = Seen(attention: attention, completion: completion)
      guard let prior, (thread["archivedAt"] ?? .null).isNull else { continue }
      let kind: String?
      if let attention, attention != prior.attention {
        kind = "input"
      } else if thread["latestRunStopRequested"]?.bool != true, let completion,
        prior.completion == nil || completion > prior.completion!
      {
        kind = "completion"
      } else {
        kind = nil
      }
      guard let kind else { continue }
      let watching = NSApplication.shared.isActive && openThreadId == id
      if watching { continue }
      let title =
        kind == "completion" ? "Thread completed"
        : status == "approval" ? "Approval needed"
        : status == "limited" ? "Usage limit reached"
        : status == "failed" ? "Thread failed" : "Input needed"
      post(title: title, body: thread["title"]?.string ?? "", threadId: id, kind: kind)
    }
    previous = next
    // Every write redraws the Dock tile, and this runs on each shell update.
    let badge = pending > 0 ? String(pending) : nil
    if NSApplication.shared.dockTile.badgeLabel != badge { NSApplication.shared.dockTile.badgeLabel = badge }
  }

  private func post(title: String, body: String, threadId: String, kind: String) {
    Debug.trace("notify: \(title) — \(body)")
    guard ClientSettings.notifications else { return }
    // Banners need a signed app; an ad-hoc build is refused, so bounce the
    // Dock icon instead: until noticed for input, once for a completion.
    guard let center, authorized else {
      NSApplication.shared.requestUserAttention(kind == "completion" ? .informationalRequest : .criticalRequest)
      return
    }
    let content = UNMutableNotificationContent()
    content.title = title
    content.body = body
    content.sound = .default
    content.threadIdentifier = threadId
    content.userInfo = ["threadId": threadId]
    center.add(UNNotificationRequest(identifier: "\(threadId)-\(UUID())", content: content, trigger: nil))
  }

  nonisolated func userNotificationCenter(
    _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
  ) async {
    guard let threadId = response.notification.request.content.userInfo["threadId"] as? String else { return }
    await MainActor.run {
      NSApplication.shared.activate()
      open(threadId)
    }
  }

  nonisolated func userNotificationCenter(
    _ center: UNUserNotificationCenter, willPresent notification: UNNotification
  ) async -> UNNotificationPresentationOptions {
    [.banner, .sound]
  }
}
