import SwiftUI
import T3Core
import T3Net

/// MessagesTimeline.tsx `WorkingTimelineRow`: "Working for 12s" under the
/// transcript while a run is active. The label ticks once a second, only
/// while this row is on screen, which is the web's cadence too.
struct WorkingRow: View {
  static let id = "working-indicator-row"
  /// Run start in ms since 1970; nil while the server has not reported it.
  let startedAt: Double?

  var body: some View {
    HStack {
      if let startedAt {
        TimelineView(.periodic(from: .now, by: 1)) { context in
          Text("Working for \(Self.elapsed(from: startedAt, to: context.date))")
        }
      } else {
        Text("Working...")
      }
      Spacer()
    }
    .font(Theme.Text.base)
    .monospacedDigit()
    .foregroundStyle(Theme.mutedForeground)
    .padding(.horizontal, Zoom.px(4))
    .frame(height: Zoom.px(24))
    .padding(.top, Zoom.px(4)).padding(.bottom, Zoom.px(8))
    .overlay(alignment: .bottom) { Rectangle().fill(Theme.border.opacity(0.6)).frame(height: 1) }
  }

  /// `formatWorkingTimer`: whole seconds under a minute, then `formatDuration`.
  static func elapsed(from start: Double, to now: Date) -> String {
    let seconds = max(0, Int((now.timeIntervalSince1970 * 1000 - start) / 1000))
    return seconds < 60 ? "\(seconds)s" : TimelineItem.duration(Double(seconds) * 1000)
  }
}

/// Saved prompts (`promptStash.*`): the environment's list, newest first.
/// The server pushes the whole list on every change.
@MainActor @Observable final class PromptStash {
  struct Entry: Identifiable, Equatable {
    let id: String
    let prompt: String
    let createdAt: Double?
    let attachmentCount: Int
  }

  var entries: [Entry] = []
  var error: String?

  func run(_ connection: RpcConnection) async {
    do {
      for try await batch in connection.stream("promptStash.subscribe", payload: [:]) {
        guard let list = batch.last?.array else { continue }
        let next = list.compactMap { item -> Entry? in
          guard let id = item["id"]?.string else { return nil }
          let images = Int(item["imageCount"]?.number ?? 0) + (item["droppedImageNames"]?.array?.count ?? 0)
          return Entry(
            id: id, prompt: item["prompt"]?.string ?? "", createdAt: item["createdAt"]?.string.flatMap(Sidebar.parse),
            attachmentCount: images + (item["files"]?.array?.count ?? 0))
        }
        if next != entries { entries = next }
        Debug.trace("prompt stash entries \(entries.count)")
      }
    } catch {
      // Servers without the stash capability reject the subscription; the badge stays hidden.
      Debug.trace("prompt stash unavailable: \(error)")
    }
  }

  /// Saves the prompt text. Attachments stay in the composer: this client does not stash them yet.
  func save(_ prompt: String, connection: RpcConnection) async -> Bool {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let entry: JSON = [
      "id": .string(UUID().uuidString.lowercased()), "createdAt": .string(formatter.string(from: Date())),
      "prompt": .string(prompt), "attachments": [], "droppedImageNames": [],
    ]
    do {
      _ = try await connection.call("promptStash.save", payload: ["entry": entry])
      return true
    } catch {
      self.error = "Could not save the prompt: \(error)"
      return false
    }
  }

  func prompt(_ id: String, connection: RpcConnection) async -> String? {
    do {
      return try await connection.call("promptStash.get", payload: ["id": .string(id)])["prompt"]?.string
    } catch {
      self.error = "Could not load the saved prompt: \(error)"
      return nil
    }
  }

  func delete(_ id: String, connection: RpcConnection) async {
    do {
      _ = try await connection.call("promptStash.delete", payload: ["id": .string(id)])
    } catch {
      self.error = "Could not delete the saved prompt: \(error)"
    }
  }

  /// ComposerStashMenu.tsx `stashEntrySnippet`.
  static func snippet(_ entry: Entry) -> String {
    let text = entry.prompt.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    if !text.isEmpty { return text.count > 90 ? String(text.prefix(90)) + "…" : text }
    if entry.attachmentCount == 0 { return "(empty)" }
    return "(\(entry.attachmentCount) attachment\(entry.attachmentCount == 1 ? "" : "s"))"
  }
}

/// ComposerStashBadge.tsx: a "Saved N" shoulder tab on the composer's top edge.
struct StashBadge: View {
  let count: Int
  let open: () -> Void
  @State private var hovering = false

  var body: some View {
    Button(action: open) {
      HStack(spacing: Zoom.px(4)) {
        Image(systemName: "bookmark").font(.scaled(10))
          .frame(width: Zoom.px(20))
        Text("Saved")
        Text("\(count)").fontWeight(.medium).monospacedDigit()
          .frame(minWidth: Zoom.px(20))
      }
      .font(Theme.Text.xs)
      .foregroundStyle(hovering ? Theme.foreground : Theme.mutedForeground)
      .padding(.horizontal, Zoom.px(4))
      .padding(.top, Zoom.px(5))
      .padding(.bottom, Zoom.px(5))
      .background(Theme.card, in: UnevenRoundedRectangle(topLeadingRadius: Zoom.px(16), topTrailingRadius: Zoom.px(16)))
      .overlay {
        UnevenRoundedRectangle(topLeadingRadius: Zoom.px(16), topTrailingRadius: Zoom.px(16))
          .strokeBorder(Theme.composerOutline)
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hovering = $0 }
    .help("Saved prompts")
    .accessibilityLabel("Saved prompts: \(count). Open saved prompts.")
  }
}

/// ComposerStashMenu.tsx: restore copies a prompt into the composer and keeps it saved.
struct StashMenu: View {
  let stash: PromptStash
  let restore: (PromptStash.Entry) -> Void
  let delete: (PromptStash.Entry) -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: Zoom.px(2)) {
      HStack(spacing: Zoom.px(4)) {
        Image(systemName: "bookmark").font(.scaled(10)).frame(width: Zoom.px(20))
        Text("Saved").foregroundStyle(Theme.mutedForeground)
        Spacer()
        Text("\(stash.entries.count)").fontWeight(.medium).monospacedDigit().foregroundStyle(Theme.mutedForeground)
      }
      .padding(.horizontal, Zoom.px(4)).frame(height: Zoom.px(24))
      ScrollView {
        VStack(alignment: .leading, spacing: 1) {
          ForEach(stash.entries) { entry in StashMenuRow(entry: entry, restore: restore, delete: delete) }
        }
      }
      .frame(maxHeight: Zoom.px(384))
      .fixedSize(horizontal: false, vertical: true)
      if let error = stash.error { Text(error).foregroundStyle(Theme.error).lineLimit(2) }
    }
    .font(Theme.Text.xs)
    .padding(Zoom.px(6))
    .frame(width: Zoom.px(420))
  }
}

private struct StashMenuRow: View {
  let entry: PromptStash.Entry
  let restore: (PromptStash.Entry) -> Void
  let delete: (PromptStash.Entry) -> Void
  @State private var hovering = false

  var body: some View {
    HStack(spacing: Zoom.px(4)) {
      Button { restore(entry) } label: {
        HStack(spacing: Zoom.px(4)) {
          Color.clear.frame(width: Zoom.px(20), height: 1)
          Text(PromptStash.snippet(entry)).foregroundStyle(Theme.foreground.opacity(0.9)).lineLimit(1)
          Spacer(minLength: Zoom.px(8))
          Text(RowTime.label(entry.createdAt, now: Date())).monospacedDigit().foregroundStyle(Theme.mutedForeground)
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .help("Restore into the composer")
      Button { delete(entry) } label: {
        Image(systemName: "trash").font(.scaled(10))
      }
      .buttonStyle(.plain)
      .accessibilityLabel("Delete saved prompt")
      .foregroundStyle(Theme.mutedForeground)
      .opacity(hovering ? 1 : 0)
      .help("Delete saved prompt")
      .accessibilityLabel("Delete saved prompt")
    }
    .padding(.horizontal, Zoom.px(4))
    .frame(height: Zoom.px(26))
    .background(hovering ? Theme.accent : .clear, in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
    .onHover { hovering = $0 }
  }
}
