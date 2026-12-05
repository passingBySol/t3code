import SwiftUI
import T3Core

/// A sidebar thread row with Sidebar.tsx's hover actions in place of the
/// relative time: snooze and settle on live rows, wake on snoozed rows,
/// un-settle on settled rows.
struct SidebarThreadRow: View {
  let thread: ThreadRow
  let time: String
  let shelf: Shelf
  let active: Bool
  let select: () -> Void
  let perform: (ThreadAction) -> Void
  let customSnooze: () -> Void
  @State private var hovered = false

  var body: some View {
    Button(action: select) {
      ThreadRowView(thread: thread, time: time, shelf: shelf, active: active, hidesTime: hovered)
        .equatable()
    }
    .buttonStyle(.plain)
    .overlay(alignment: .trailing) {
      if hovered { actions.padding(.trailing, Zoom.px(6)) }
    }
    .onHover { hovered = $0 }
  }

  @ViewBuilder private var actions: some View {
    HStack(spacing: 0) {
      switch shelf {
      case .snoozed:
        RowActionButton(icon: "alarm", label: "Wake thread now") { perform(.unsnooze) }
      case .settled:
        RowActionButton(icon: "arrow.uturn.backward", label: "Un-settle thread") { perform(.unsettle) }
      case .pinned, .active:
        Menu {
          SnoozeMenuItems(snooze: { perform(.snooze(until: $0)) }, custom: customSnooze)
        } label: {
          Image(systemName: "clock").font(.scaled(11))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .foregroundStyle(Theme.mutedForeground)
        .frame(width: Zoom.px(22), height: Zoom.px(22))
        .help("Snooze thread")
        .accessibilityLabel("Snooze thread")
        RowActionButton(icon: "checkmark", label: "Settle thread") { perform(.settle) }
      }
    }
  }
}

private struct RowActionButton: View {
  let icon: String
  let label: String
  let action: () -> Void
  @State private var hovered = false

  var body: some View {
    Button(action: action) {
      Image(systemName: icon).font(.scaled(11))
        .foregroundStyle(hovered ? Theme.foreground : Theme.mutedForeground)
        .frame(width: Zoom.px(22), height: Zoom.px(22))
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hovered = $0 }
    .help(label)
    .accessibilityLabel(label)
  }
}

/// threadActionMenu.logic.ts snooze children: the presets, then "Custom…".
struct SnoozeMenuItems: View {
  let snooze: (Date) -> Void
  let custom: () -> Void

  var body: some View {
    ForEach(SnoozePreset.all(now: Date()), id: \.label) { preset in
      Button("\(preset.label) (\(preset.when))") { snooze(preset.until) }
    }
    Divider()
    Button("Custom…", action: custom)
  }
}

/// CustomSnoozeDialog.tsx: a wake time, or a duration from now.
struct CustomSnoozeSheet: View {
  let title: String
  let snooze: (Date) -> Void
  let cancel: () -> Void
  @State private var byDuration = false
  @State private var until = Date().addingTimeInterval(2 * 3600)
  @State private var amount = 2
  @State private var unit = Calendar.Component.hour

  private var wake: Date {
    byDuration ? Calendar.current.date(byAdding: unit, value: amount, to: Date()) ?? Date() : until
  }

  var body: some View {
    VStack(alignment: .leading, spacing: Zoom.px(14)) {
      VStack(alignment: .leading, spacing: Zoom.px(4)) {
        Text("Custom snooze").font(.ui(.headline))
        Text("Choose when “\(title)” returns to the active list.").font(Theme.Text.xs)
          .foregroundStyle(Theme.mutedForeground)
      }
      Picker("Schedule type", selection: $byDuration) {
        Text("Date and time").tag(false)
        Text("Duration").tag(true)
      }
      .pickerStyle(.segmented)
      .labelsHidden()
      if byDuration {
        HStack {
          Stepper(value: $amount, in: 1...999) { Text("\(amount)").monospacedDigit() }
          Picker("Unit", selection: $unit) {
            Text("Minutes").tag(Calendar.Component.minute)
            Text("Hours").tag(Calendar.Component.hour)
            Text("Days").tag(Calendar.Component.day)
          }
          .labelsHidden()
          .fixedSize()
        }
      } else {
        // The automatic style opens its calendar on Return; the field leaves Return to the Snooze button.
        DatePicker("Wake at", selection: $until, in: Date()..., displayedComponents: [.date, .hourAndMinute])
          .datePickerStyle(.stepperField)
      }
      HStack {
        Spacer()
        Button("Cancel", role: .cancel, action: cancel).keyboardShortcut(.cancelAction)
        Button("Snooze") { snooze(wake) }.keyboardShortcut(.defaultAction).disabled(wake <= Date())
      }
    }
    .padding(Zoom.px(20))
    .frame(width: Zoom.px(360))
    // A focused control can claim Return before the default button sees it.
    .onKeyPress(.return) {
      guard wake > Date() else { return .ignored }
      snooze(wake)
      return .handled
    }
  }
}

/// The footer status after a settle, snooze, unpin or archive; a click undoes it.
struct UndoNotice: View {
  let model: AppModel

  var body: some View {
    if let notice = model.undoNotice {
      let key = Shortcuts.shared.label("thread.undo") ?? "⌘Z"
      Button {
        _ = model.undoLastAction()
      } label: {
        Text("\(notice), \(key) to undo")
          .font(Theme.Text.xs).foregroundStyle(Theme.mutedForeground)
          .padding(.horizontal, Zoom.px(8)).frame(maxWidth: .infinity, minHeight: Zoom.px(28), alignment: .leading)
          .background(Theme.sidebarRowHover, in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityHint("Undoes the last action")
    }
  }
}
