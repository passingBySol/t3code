import SwiftUI

/// One palette row (CommandPalette.logic.ts `CommandPaletteItem`).
struct PaletteItem: Identifiable {
  enum Action {
    case run(() -> Void)
    /// Opens a nested page (`kind: "submenu"`).
    case page(PalettePage)
  }

  enum Icon {
    case symbol(String)
    case project(String)
    case glyph(LucideGlyph.Kind)
    /// A theme's light and dark canvas and accent colors.
    case theme(light: [UInt32], dark: [UInt32])
  }

  enum Subtitle {
    case text(String)
    /// `Local · /path`, or a server icon with the host for remote environments.
    case location(remote: Bool, label: String, path: String)
    /// ThreadCommandSubtitle.tsx.
    case thread(project: String?, environment: String, branch: String?, worktree: Bool, current: Bool)
  }

  struct ContentMatch {
    let fromUser: Bool
    let snippet: String
    let query: String
  }

  let id: String
  let title: String
  /// Bold text after the title, as in "New thread in **t3code**".
  var emphasis: String?
  var subtitle: Subtitle?
  var icon: Icon
  /// The first term ranks highest; later terms rank lower.
  var searchTerms: [String]
  /// A keybinding command whose label shows on the right and which runs this item while the palette is open.
  var shortcut: String?
  var trailing: String?
  var timestamp: String?
  var recency: Double?
  var status: (icon: String, color: Color, label: String)?
  var pullRequest: PullRequestBadge?
  var contentMatch: ContentMatch?
  var disabled = false
  let action: Action

  /// Normalized once, so filtering a keystroke is only substring checks.
  fileprivate(set) var normalizedTerms: [String] = []
  fileprivate(set) var haystack = ""

  init(
    id: String, title: String, emphasis: String? = nil, subtitle: Subtitle? = nil, icon: Icon, searchTerms: [String],
    shortcut: String? = nil, trailing: String? = nil, disabled: Bool = false, action: Action
  ) {
    self.id = id
    self.title = title
    self.emphasis = emphasis
    self.subtitle = subtitle
    self.icon = icon
    self.searchTerms = searchTerms
    self.shortcut = shortcut
    self.trailing = trailing
    self.disabled = disabled
    self.action = action
    reindex()
  }

  mutating func reindex() {
    normalizedTerms = searchTerms.filter { !$0.isEmpty }.map(PaletteSearch.normalize)
    haystack = PaletteSearch.normalize(searchTerms.joined(separator: " "))
  }

  var isPage: Bool { if case .page = action { true } else { false } }
}

struct PaletteGroup: Identifiable {
  let id: String
  let label: String
  var items: [PaletteItem]
}

/// A nested view pushed by a submenu item (`CommandPaletteView`).
struct PalettePage {
  let id: String
  let icon: String
  let groups: [PaletteGroup]
}

/// CommandPalette.logic.ts `filterCommandPaletteGroups` and its ranking.
enum PaletteSearch {
  /// utils.ts `normalizeSearchText`: NFKD, marks removed, lowercased, whitespace collapsed.
  static func normalize(_ value: String) -> String {
    let scalars = value.decomposedStringWithCompatibilityMapping.unicodeScalars.filter {
      switch $0.properties.generalCategory {
      case .nonspacingMark, .spacingMark, .enclosingMark: false
      default: true
      }
    }
    return String(String.UnicodeScalarView(scalars)).lowercased()
      .split(whereSeparator: \.isWhitespace).joined(separator: " ")
  }

  static func filter(
    _ groups: [PaletteGroup], query: String, inPage: Bool, projects: [PaletteItem], threads: [PaletteItem]
  ) -> [PaletteGroup] {
    let actionsOnly = query.hasPrefix(">")
    let needle = normalize(actionsOnly ? String(query.dropFirst()) : query)
    if needle.isEmpty {
      return actionsOnly ? groups.filter { $0.id == "actions" } : groups
    }
    let tokens = needle.split(separator: " ").map(String.init)
    var searchable = groups
    if actionsOnly {
      searchable = searchable.filter { $0.id == "actions" }
    } else if !inPage {
      searchable = searchable.filter { $0.id != "recent-threads" }
      if !projects.isEmpty { searchable.append(PaletteGroup(id: "projects-search", label: "Projects", items: projects)) }
      if !threads.isEmpty { searchable.append(PaletteGroup(id: "threads-search", label: "Threads", items: threads)) }
    }
    return searchable.compactMap { group in
      let ranked = group.items.enumerated().compactMap { index, item -> (item: PaletteItem, index: Int, rank: Int)? in
        guard tokens.allSatisfy(item.haystack.contains) else { return nil }
        return (item, index, rank(item, needle: needle, tokens: tokens))
      }
      .sorted { left, right in
        if left.rank != right.rank { return left.rank > right.rank }
        let (a, b) = (left.item.recency ?? 0, right.item.recency ?? 0)
        if a != b { return a > b }
        return left.index < right.index
      }
      return ranked.isEmpty ? nil : PaletteGroup(id: group.id, label: group.label, items: ranked.map(\.item))
    }
  }

  private static func rank(_ item: PaletteItem, needle: String, tokens: [String]) -> Int {
    for (index, field) in item.normalizedTerms.enumerated() {
      guard let fieldRank = rank(field: field, needle: needle, tokens: tokens) else { continue }
      if index == 0 && item.recency != nil { return 1_000 + (fieldRank == 3 ? 1 : 0) }
      return 1_000 - index * 100 + fieldRank
    }
    return 0
  }

  private static func rank(field: String, needle: String, tokens: [String]) -> Int? {
    guard !field.isEmpty, tokens.allSatisfy(field.contains) else { return nil }
    if field == needle { return 3 }
    if field.hasPrefix(needle) { return 2 }
    if field.contains(needle) { return 1 }
    return 0
  }

  /// timestampFormat.ts `formatRelativeTimeLabel`.
  static func relativeTime(_ ms: Double?, now: Date) -> String? {
    guard let ms else { return nil }
    let minutes = Int(max(0, now.timeIntervalSince1970 * 1000 - ms) / 60_000)
    if minutes < 1 { return "just now" }
    if minutes < 60 { return "\(minutes)m ago" }
    if minutes < 24 * 60 { return "\(minutes / 60)h ago" }
    return "\(minutes / (24 * 60))d ago"
  }
}
