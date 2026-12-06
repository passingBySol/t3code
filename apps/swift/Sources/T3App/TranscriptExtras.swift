import AppKit
import SwiftUI
import T3Core

/// TimelineSystemDivider.tsx: a centered label between two hairlines, as a
/// pill button when it has an action.
struct SystemDividerRow: View {
  let icon: String
  let label: String
  var detail = ""
  var danger = false
  var actionLabel: String?
  /// Shown in the pill, for an action the label alone does not suggest.
  var actionText: String?
  /// Shown after the label in place of `detail`, without its "·".
  var accessory: AnyView?
  var action: (() -> Void)?
  @State private var hovering = false

  var body: some View {
    HStack(spacing: Zoom.px(8)) {
      line
      if let action {
        Button(action: action) {
          content
            .padding(.horizontal, Zoom.px(10)).padding(.vertical, Zoom.px(4))
            .background(hovering ? Theme.accent : Theme.background, in: Capsule())
            .overlay(Capsule().strokeBorder(Theme.border.opacity(0.7)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .rowHelp(actionLabel ?? label)
        .accessibilityLabel(actionLabel ?? label)
        .layoutPriority(1)
      } else {
        content.padding(.horizontal, Zoom.px(8)).padding(.vertical, Zoom.px(4)).layoutPriority(1)
      }
      line
    }
    .font(.scaled(11))
    .foregroundStyle(danger ? Theme.error : Theme.mutedForeground)
    .padding(.vertical, Zoom.px(4))
  }

  private var line: some View {
    Rectangle().fill(Theme.border.opacity(0.7)).frame(height: 1).accessibilityHidden(true)
  }

  private var content: some View {
    HStack(spacing: Zoom.px(6)) {
      Image(systemName: icon).font(.scaled(10, weight: .semibold)).accessibilityHidden(true)
      Text(label).fontWeight(.medium).fixedSize()
      if let accessory {
        accessory
      } else if !detail.isEmpty {
        // Wraps to a second line before truncating; the hairlines take only what is left.
        CappedWidth(width: Zoom.px(320)) {
          Text("· \(detail)").opacity(0.7).lineLimit(2).truncationMode(.tail)
            .fixedSize(horizontal: false, vertical: true)
        }
        .layoutPriority(1)
      }
      if let actionText {
        Text("· \(actionText)").fontWeight(.semibold).foregroundStyle(Theme.foreground).fixedSize()
      }
    }
  }
}

/// MessagesTimeline.tsx message actions: shown while the pointer is on the
/// message, in a strip that always keeps its height so rows never jump.
struct MessageActionsBar: View {
  struct Action: Identifiable {
    let label: String
    let icon: String
    let run: () -> Void
    var id: String { label }
  }

  let actions: [Action]
  let visible: Bool
  var alignment = Alignment.leading

  var body: some View {
    HStack(spacing: Zoom.px(2)) {
      ForEach(actions) { action in
        Button(action: action.run) {
          Image(systemName: action.icon)
            .font(.scaled(12))
            .frame(width: Zoom.px(24), height: Zoom.px(24))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Theme.mutedForeground)
        .rowHelp(action.label)
        .accessibilityLabel(action.label)
      }
    }
    .frame(maxWidth: .infinity, alignment: alignment)
    .frame(height: Zoom.px(24))
    .opacity(visible ? 1 : 0)
    .allowsHitTesting(visible)
  }
}

/// ChatView's environment-unavailable banner: the thread keeps its last
/// content while its server reconnects.
struct ReconnectingBanner: View {
  let label: String
  let detail: String

  var body: some View {
    HStack(spacing: Zoom.px(8)) {
      Image(systemName: "wifi.exclamationmark").foregroundStyle(Theme.warning).accessibilityHidden(true)
      Text("\(label) is reconnecting").fontWeight(.medium)
      if !detail.isEmpty {
        Text(detail).foregroundStyle(Theme.mutedForeground).lineLimit(1).truncationMode(.tail)
      }
      Spacer(minLength: 0)
    }
    .font(.scaled(12))
    .padding(.horizontal, Zoom.px(12)).padding(.vertical, Zoom.px(8))
    .background(Theme.warning.opacity(0.12), in: RoundedRectangle(cornerRadius: Theme.radius))
    .overlay(RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(Theme.warning.opacity(0.35)))
    .accessibilityElement(children: .combine)
  }
}

/// ProviderSubagentBar.tsx: a provider's own subagent takes no messages, so
/// this status bar stands where the composer would.
struct SubagentFooterBar: View {
  let model: String
  let effort: String?
  let run: ThreadExtras.RunTiming?
  let openParent: (() -> Void)?

  var body: some View {
    HStack(spacing: Zoom.px(12)) {
      HStack(spacing: Zoom.px(8)) {
        Text(model).fontWeight(.medium).foregroundStyle(Theme.foreground).lineLimit(1)
        if let effort { Text(effort).foregroundStyle(Theme.mutedForeground) }
      }
      // Ticks once a second only while the subagent works.
      Group {
        if let run, Self.live(run.status) {
          TimelineView(.periodic(from: .now, by: 1)) { context in
            Text(Self.status(run, now: context.date.timeIntervalSince1970 * 1000))
          }
        } else {
          Text(Self.status(run, now: 0))
        }
      }
      .foregroundStyle(Theme.mutedForeground).monospacedDigit().lineLimit(1)
      Spacer(minLength: 0)
      Text("Runs on its own").foregroundStyle(Theme.mutedForeground)
      if let openParent {
        Button("Open parent", systemImage: "arrow.up.left", action: openParent)
          .buttonStyle(.borderless)
      }
    }
    .font(.scaled(13))
    .padding(.leading, Zoom.px(20)).padding(.trailing, Zoom.px(8))
    .frame(minHeight: Zoom.px(48))
  }

  /// threadExecution.ts `formatProviderSubagentStatus`.
  static func live(_ status: String) -> Bool { ["preparing", "queued", "starting", "running", "waiting"].contains(status) }

  static func status(_ run: ThreadExtras.RunTiming?, now: Double) -> String {
    guard let run else { return "Starting" }
    let isLive = Self.live(run.status)
    let label =
      switch run.status {
      case "waiting": "Waiting"
      case "completed": "Completed"
      case "interrupted": "Interrupted"
      case "failed": "Failed"
      case "cancelled", "rolled_back": "Cancelled"
      default: isLive ? "Working" : "Idle"
      }
    guard isLive || run.status == "completed", let start = run.startedAt, let end = isLive ? now : run.completedAt
    else { return label }
    let elapsed = TimelineItem.duration(max(1_000, ((end - start) / 1_000).rounded(.down) * 1_000))
    return isLive ? "\(label) \(elapsed)" : "\(label) in \(elapsed)"
  }
}

/// Find-in-thread state for one row: whether it holds matches, and the query
/// to mark in text the row draws itself.
struct FindMark: Hashable {
  var query = ""
  var active = false

  /// `text` with every case-insensitive occurrence of `query` tinted, as the
  /// web's find highlights do.
  func highlighting(_ text: String) -> AttributedString { highlighting(AttributedString(text)) }

  /// Keeps the text's own styling (Markdown links, code colors) under the marks.
  func highlighting(_ text: AttributedString) -> AttributedString {
    var attributed = text
    guard !query.isEmpty else { return attributed }
    var searchStart = attributed.startIndex
    while searchStart < attributed.endIndex,
      let range = attributed[searchStart...].range(of: query, options: [.caseInsensitive, .diacriticInsensitive])
    {
      attributed[range].backgroundColor = Color.orange.opacity(active ? 0.55 : 0.3)
      searchStart = range.upperBound
    }
    return attributed
  }
}

private struct FindMarkKey: EnvironmentKey {
  static let defaultValue: FindMark? = nil
}

extension EnvironmentValues {
  var findMark: FindMark? {
    get { self[FindMarkKey.self] }
    set { self[FindMarkKey.self] = newValue }
  }
}

extension View {
  /// A soft tint behind a row with find matches, stronger on the active one,
  /// for rows that do not mark the matching words themselves.
  func findTint(_ mark: FindMark?) -> some View {
    background {
      if let mark {
        RoundedRectangle(cornerRadius: Zoom.px(8))
          .fill(Color.orange.opacity(mark.active ? 0.14 : 0.06))
          .overlay {
            if mark.active { RoundedRectangle(cornerRadius: Zoom.px(8)).strokeBorder(Color.orange.opacity(0.6)) }
          }
          .padding(Zoom.px(-6))
      }
    }
  }
}
