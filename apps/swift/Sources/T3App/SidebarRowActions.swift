import SwiftUI
import T3Core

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
