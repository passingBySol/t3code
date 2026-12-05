import SwiftUI

/// One palette result (CommandPaletteResults.tsx `CommandPaletteResultRow`).
struct PaletteRow: View {
  let item: PaletteItem
  let highlighted: Bool
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      HStack(alignment: item.subtitle == nil && item.contentMatch == nil ? .center : .top, spacing: Zoom.px(10)) {
        icon.frame(width: Zoom.px(18), height: Zoom.px(18))
        VStack(alignment: .leading, spacing: Zoom.px(2)) {
          HStack(spacing: Zoom.px(6)) {
            if let status = item.status {
              Image(systemName: status.icon).font(.scaled(11, weight: .medium))
                .foregroundStyle(highlighted ? .white : status.color).help(status.label).accessibilityLabel(status.label)
            }
            title.lineLimit(1)
          }
          if let match = item.contentMatch { excerpt(match).lineLimit(1) }
          if let subtitle = item.subtitle { PaletteSubtitleView(subtitle: subtitle).lineLimit(1) }
        }
        Spacer(minLength: Zoom.px(8))
        trailing
      }
      .foregroundStyle(highlighted ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
      .padding(.horizontal, Zoom.px(8))
      .padding(.vertical, Zoom.px(6))
      .frame(minHeight: Zoom.px(32))
      .background {
        if highlighted { RoundedRectangle(cornerRadius: Zoom.px(7)).fill(Color.accentColor) }
      }
      .opacity(item.disabled ? 0.64 : 1)
      .contentShape(Rectangle())
      .environment(\.paletteRowHighlighted, highlighted)
    }
    .buttonStyle(.plain)
    .disabled(item.disabled)
  }

  private var title: Text {
    let base = Text(item.title)
    guard let emphasis = item.emphasis else { return base }
    return Text("\(base) \(Text(emphasis).fontWeight(.semibold))")
  }

  @ViewBuilder private var icon: some View {
    switch item.icon {
    case .symbol(let name):
      Image(systemName: name).font(.scaled(13)).foregroundStyle(highlighted ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary))
    case .project(let name):
      ProjectMonogram(name: name)
    case .glyph(let kind):
      LucideGlyph(kind: kind).icon(size: Zoom.px(15)).foregroundStyle(highlighted ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary))
    case .theme(let light, let dark):
      HStack(spacing: -Zoom.px(4)) {
        ForEach([light, dark].indices, id: \.self) { index in
          let colors = index == 0 ? light : dark
          Circle().fill(Color(hex: colors.first ?? 0))
            .overlay { Circle().fill(Color(hex: colors.count > 9 ? colors[9] : 0)).padding(Zoom.px(3)) }
            .overlay { Circle().strokeBorder(Color.primary.opacity(0.2)) }
            .frame(width: Zoom.px(12), height: Zoom.px(12))
        }
      }
      .accessibilityHidden(true)
    }
  }

  @ViewBuilder private var trailing: some View {
    let secondary = highlighted ? AnyShapeStyle(.white.opacity(0.85)) : AnyShapeStyle(.secondary)
    HStack(spacing: Zoom.px(8)) {
      if let pr = item.pullRequest {
        HStack(spacing: 2) {
          LucideGlyph(kind: .pullRequest).icon(size: Zoom.px(11))
          Text(pr.text).monospacedDigit()
        }
        .font(.scaled(11)).foregroundStyle(highlighted ? AnyShapeStyle(.white) : AnyShapeStyle(pr.color))
      }
      if let trailing = item.trailing { Text(trailing).font(.scaled(11)).foregroundStyle(secondary) }
      if let timestamp = item.timestamp {
        Text(timestamp).font(.scaled(11)).monospacedDigit().foregroundStyle(secondary)
      }
      if let command = item.shortcut, let label = Shortcuts.shared.label(command) {
        Text(label).font(.scaled(12, weight: .medium)).tracking(1.5).foregroundStyle(secondary)
      }
      if item.isPage {
        Image(systemName: "chevron.right").font(.scaled(11, weight: .semibold)).foregroundStyle(secondary)
      }
    }
    .frame(minHeight: Zoom.px(18))
  }

  /// ThreadSearchMatch.tsx: who said it, then the snippet with the query in bold.
  private func excerpt(_ match: PaletteItem.ContentMatch) -> some View {
    var who = AttributedString(match.fromUser ? "You: " : "Agent: ")
    who.foregroundColor = highlighted ? .white : match.fromUser ? Theme.info : Theme.success
    var snippet = AttributedString(match.snippet)
    let needle = match.query.trimmingCharacters(in: .whitespaces)
    if !needle.isEmpty {
      var cursor = snippet.startIndex
      while let range = snippet[cursor...].range(of: needle, options: .caseInsensitive) {
        snippet[range].inlinePresentationIntent = .stronglyEmphasized
        cursor = range.upperBound
      }
    }
    return Text(who + snippet).font(.scaled(11))
      .foregroundStyle(highlighted ? AnyShapeStyle(.white.opacity(0.85)) : AnyShapeStyle(.secondary))
  }
}

private struct PaletteRowHighlightedKey: EnvironmentKey {
  static let defaultValue = false
}

extension EnvironmentValues {
  var paletteRowHighlighted: Bool {
    get { self[PaletteRowHighlightedKey.self] }
    set { self[PaletteRowHighlightedKey.self] = newValue }
  }
}

/// The muted line under a title: a location, a thread's project and branch, or plain text.
struct PaletteSubtitleView: View {
  let subtitle: PaletteItem.Subtitle
  @Environment(\.paletteRowHighlighted) private var highlighted

  var body: some View {
    HStack(spacing: Zoom.px(4)) {
      switch subtitle {
      case .text(let text):
        Text(text).truncationMode(.middle)
      case .location(let remote, let label, let path):
        if remote { Image(systemName: "server.rack").font(.scaled(9)).accessibilityHidden(true) }
        Text(label)
        dot
        Text(path).truncationMode(.middle)
      case .thread(let project, let environment, let branch, let worktree, let current):
        if let project, !project.isEmpty {
          ProjectMonogram(name: project).scaleEffect(0.75).frame(width: Zoom.px(12), height: Zoom.px(12))
          Text(project)
          dot
          Text(environment).layoutPriority(1)
        }
        if let branch, !branch.isEmpty {
          if project?.isEmpty == false { dot }
          Image(systemName: worktree ? "arrow.triangle.branch" : "folder").font(.scaled(9)).accessibilityHidden(true)
          Text(branch).truncationMode(.middle)
        }
        if current && (project?.isEmpty == false || branch?.isEmpty == false) { dot }
        if current { Text("Current thread").layoutPriority(1) }
      }
    }
    .font(.scaled(11))
    .foregroundStyle(highlighted ? AnyShapeStyle(.white.opacity(0.8)) : AnyShapeStyle(.secondary))
  }

  private var dot: some View { Text("·").foregroundStyle(.tertiary) }
}
