import SwiftUI
import T3Core

/// Timestamps and labels for the sidebar's right-aligned relative time.
enum RowTime {
  static func activity(_ thread: JSON) -> Double? {
    (thread["latestUserMessageAt"]?.string ?? thread["updatedAt"]?.string).flatMap(Sidebar.parse)
  }

  /// threadSort.ts `resolveSettledThreadTimestamp`.
  static func settled(_ thread: JSON) -> Double? {
    if let settled = thread["settledAt"]?.string.flatMap(Sidebar.parse) { return settled }
    let run = thread["latestRun"]
    return [
      thread["latestUserMessageAt"], run?["requestedAt"], run?["startedAt"], run?["completedAt"],
    ].compactMap { $0?.string.flatMap(Sidebar.parse) }.max()
  }

  /// `formatRelativeElapsed` compacted as the sidebar shows it: "now", "49m", "6h", "3d".
  static func label(_ ms: Double?, now: Date) -> String {
    guard let ms else { return "" }
    let minutes = Int(max(0, now.timeIntervalSince1970 * 1000 - ms) / 60_000)
    if minutes < 1 { return "now" }
    if minutes < 60 { return "\(minutes)m" }
    if minutes < 24 * 60 { return "\(minutes / 60)h" }
    return "\(minutes / (24 * 60))d"
  }
}

/// threadPullRequests.ts `resolveThreadPullRequestBadge`, from the shell's links only:
/// the web's live VCS status for a lone PR is not in the shell.
struct PullRequestBadge: Equatable {
  enum Kind { case single, several, stack }
  let kind: Kind
  let text: String
  /// open, draft, merged or closed; nil while the snapshot is pending.
  let state: String?

  init?(_ thread: JSON) {
    let visible = (thread["pullRequests"]?.array ?? []).filter { $0["source"]?.string != "stack-dismissed" }
    guard let first = visible.first else { return nil }
    let states = visible.map { $0["snapshot"]?["state"]?.string ?? "open" }
    let allDraft = visible.allSatisfy {
      $0["snapshot"]?["state"]?.string == "open" && $0["snapshot"]?["isDraft"]?.bool == true
    }
    let aggregate =
      allDraft ? "draft"
      : states.contains("open") ? "open" : states.allSatisfy { $0 == "merged" } ? "merged" : "closed"
    if visible.count == 1 {
      kind = .single
      text = "\(first["number"]?.int ?? 0)"
      state = first["snapshot"]?.isNull == false ? (allDraft ? "draft" : states[0]) : nil
      return
    }
    let stacks = Set(visible.map { $0["stack"]?["id"]?.string })
    kind = stacks.count == 1 && stacks.first! != nil ? .stack : .several
    text = kind == .stack ? "\(visible.count)" : "+\(visible.count)"
    state = aggregate
  }

  var icon: String {
    if kind == .stack { return "square.stack.3d.up" }
    return state == "merged" ? "arrow.triangle.merge" : "arrow.triangle.pull"
  }

  var color: Color { Self.color(state) }

  /// `PULL_REQUEST_STATE_PRESENTATION` tones.
  static func color(_ state: String?) -> Color {
    switch state {
    case "open": Theme.adaptive(light: 0x059669, dark: 0x6EE7B7)
    case "merged": Theme.adaptive(light: 0x7C3AED, dark: 0xC4B5FD)
    case "closed": Theme.adaptive(light: 0xDC2626, dark: 0xFCA5A5)
    case "draft": Theme.adaptive(light: 0x71717A, dark: 0xA1A1AA)
    default: Theme.mutedForeground
    }
  }
}

/// The leading status glyph of a compact sidebar row (Sidebar.tsx `topStatus`).
enum RowStatus {
  static func glyph(_ thread: ThreadRow) -> (icon: String, color: Color, label: String)? {
    switch thread.status {
    case "working": ("circle.dashed", Theme.info, "Working")
    case "waiting": ("circle.dotted", Theme.mutedForeground, "Waiting")
    case "approval": ("exclamationmark.shield", Theme.warning, "Needs approval")
    case "input": ("questionmark.bubble", Theme.adaptive(light: 0x4F46E5, dark: 0xA5B4FC), "Needs your answer")
    case "limited": ("exclamationmark.circle", Theme.warning, "Usage limit reached")
    case "failed": ("exclamationmark.circle", Theme.error, "Failed")
    default: thread.unread ? ("checkmark.circle", Theme.success, "Finished — not viewed yet") : nil
    }
  }

  /// Sidebar.logic.ts `shouldRecedeSidebarThread`.
  static func recedes(_ thread: ThreadRow, active: Bool) -> Bool {
    if active || thread.status == "input" { return false }
    if thread.status == "working" || thread.status == "waiting" { return true }
    if thread.status == "ready" || thread.status == "approval" { return !thread.unread }
    return false
  }
}

/// projectIdentity.ts: a two-letter tile in a color derived from the project name.
struct ProjectMonogram: View {
  let name: String

  var body: some View {
    let (text, color) = Self.identity(name)
    Text(text)
      .font(.scaled(8, weight: .bold, design: .monospaced))
      .foregroundStyle(color)
      .frame(width: Zoom.px(16), height: Zoom.px(16))
      .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: Zoom.px(4)))
  }

  /// projectIconColors.ts, 600 in light and 400 in dark, in `PROJECT_ICON_COLORS` order.
  static let colors: [(UInt32, UInt32)] = [
    (0x4B5563, 0x9CA3AF), (0xDC2626, 0xF87171), (0xEA580C, 0xFB923C), (0xD97706, 0xFBBF24),
    (0xCA8A04, 0xFACC15), (0x65A30D, 0xA3E635), (0x16A34A, 0x4ADE80), (0x059669, 0x34D399),
    (0x0D9488, 0x2DD4BF), (0x0891B2, 0x22D3EE), (0x0284C7, 0x38BDF8), (0x2563EB, 0x60A5FA),
    (0x4F46E5, 0x818CF8), (0x7C3AED, 0xA78BFA), (0x9333EA, 0xC084FC), (0xC026D3, 0xE879F9),
    (0xDB2777, 0xF472B6), (0xE11D48, 0xFB7185),
  ]

  static func identity(_ name: String) -> (String, Color) {
    let normalized = name.precomposedStringWithCompatibilityMapping.trimmingCharacters(in: .whitespacesAndNewlines)
    let words = normalized.split { !($0.isLetter || $0.isNumber) }.map { Array($0) }
    var monogram = "PR"
    if let first = words.first, let lead = first.first {
      let second = first.dropFirst().first(where: \.isNumber)
        ?? (words.count > 1 ? words.last!.first : first.last) ?? lead
      monogram = String(String([lead, second]).uppercased().prefix(2))
    }
    let seed = normalized.lowercased().isEmpty ? "project" : normalized.lowercased()
    var index = 0
    for scalar in seed.unicodeScalars { index = (index * 31 + Int(scalar.value)) % colors.count }
    let (light, dark) = colors[index]
    return (monogram, Theme.adaptive(light: light, dark: dark))
  }
}

/// SidebarProjectGroup.tsx presets; the web keeps project colors and collapsed
/// projects client-side, so they live in UserDefaults here.
enum ProjectTint {
  static let presets: [UInt32] = [
    0xEF4444, 0xF97316, 0xEAB308, 0x22C55E, 0x14B8A6, 0x3B82F6, 0x8B5CF6, 0xEC4899, 0x64748B,
  ]
  static let opacity = 0.14

  /// `key\tRRGGBB` lines.
  static func decode(_ text: String) -> [String: UInt32] {
    var colors: [String: UInt32] = [:]
    for line in text.split(separator: "\n") {
      let parts = line.split(separator: "\t")
      if parts.count == 2, let value = UInt32(parts[1], radix: 16) { colors[String(parts[0])] = value }
    }
    return colors
  }

  static func encode(_ colors: [String: UInt32]) -> String {
    colors.map { "\($0.key)\t\(String($0.value, radix: 16))" }.sorted().joined(separator: "\n")
  }
}

/// Lucide glyphs SF Symbols lacks (git-pull-request, chart-no-axes-column,
/// panel-left, panel-left-close), on lucide's 24-unit grid.
struct LucideGlyph: Shape {
  enum Kind { case pullRequest, usage, panelLeft, panelLeftClose }
  let kind: Kind

  func path(in rect: CGRect) -> Path {
    var path = Path()
    switch kind {
    case .pullRequest:
      path.addEllipse(in: CGRect(x: 15, y: 15, width: 6, height: 6))
      path.addEllipse(in: CGRect(x: 3, y: 3, width: 6, height: 6))
      path.move(to: CGPoint(x: 13, y: 6))
      path.addLine(to: CGPoint(x: 16, y: 6))
      path.addQuadCurve(to: CGPoint(x: 18, y: 8), control: CGPoint(x: 18, y: 6))
      path.addLine(to: CGPoint(x: 18, y: 15))
      path.move(to: CGPoint(x: 6, y: 9))
      path.addLine(to: CGPoint(x: 6, y: 21))
    case .usage:
      for (x, top) in [(18.0, 10.0), (12, 4), (6, 14)] {
        path.move(to: CGPoint(x: x, y: 20))
        path.addLine(to: CGPoint(x: x, y: top))
      }
    case .panelLeft, .panelLeftClose:
      path.addRoundedRect(in: CGRect(x: 3, y: 3, width: 18, height: 18), cornerSize: CGSize(width: 2, height: 2))
      path.move(to: CGPoint(x: 9, y: 3))
      path.addLine(to: CGPoint(x: 9, y: 21))
      if kind == .panelLeftClose {
        path.move(to: CGPoint(x: 16, y: 15))
        path.addLine(to: CGPoint(x: 13, y: 12))
        path.addLine(to: CGPoint(x: 16, y: 9))
      }
    }
    let scale = min(rect.width, rect.height) / 24
    return path.applying(CGAffineTransform(scaleX: scale, y: scale).concatenating(
      CGAffineTransform(translationX: rect.minX, y: rect.minY)))
  }

  func icon(size: CGFloat) -> some View {
    stroke(style: StrokeStyle(lineWidth: max(1, size / 12), lineCap: .round, lineJoin: .round))
      .frame(width: size, height: size)
  }
}
