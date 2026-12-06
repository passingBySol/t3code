import SwiftUI
import T3Core

/// ClientSettings keys this Mac keeps, under the web's names (contracts
/// settings.ts `ClientSettingsSchema`) and defaults.
extension ClientSettings {
  /// `updated_at` (last user message), `created_at`, or `manual`.
  static var projectSortOrder: String { UserDefaults.standard.string(forKey: "sidebarProjectSortOrder") ?? "updated_at" }
  /// `locale`, `12-hour` or `24-hour`.
  static var timestampFormat: String { UserDefaults.standard.string(forKey: "timestampFormat") ?? "locale" }
  static var confirmThreadArchive: Bool { UserDefaults.standard.object(forKey: "confirmThreadArchive") as? Bool ?? false }
  static var confirmThreadDelete: Bool { UserDefaults.standard.object(forKey: "confirmThreadDelete") as? Bool ?? true }
  static var confirmThreadUnpin: Bool { UserDefaults.standard.object(forKey: "confirmThreadUnpin") as? Bool ?? false }
  /// 0 (the default) snaps panels open and closed, as the web does.
  static var panelAnimationDurationMs: Int { UserDefaults.standard.integer(forKey: "panelAnimationDurationMs") }
  static var pullRequestLinksOpenInApp: Bool {
    UserDefaults.standard.object(forKey: "pullRequestLinksOpenInApp") as? Bool ?? true
  }

  /// timestampFormat.ts `formatShortTimestamp`: hour and minute, in the
  /// system's clock unless the setting forces 12- or 24-hour.
  static func formatTime(_ date: Date) -> String {
    let formatter = DateFormatter()
    switch timestampFormat {
    case "12-hour": formatter.setLocalizedDateFormatFromTemplate("hmm a")
    case "24-hour": formatter.setLocalizedDateFormatFromTemplate("HHmm")
    default: formatter.timeStyle = .short
    }
    return formatter.string(from: date)
  }

  /// A date with the time in the chosen format, for lists such as pull request activity.
  static func formatDateTime(_ date: Date) -> String {
    "\(date.formatted(date: .abbreviated, time: .omitted)), \(formatTime(date))"
  }
}

/// Settings → General: the per-Mac rows (Organization, Behavior,
/// Confirmations in SettingsPanels.tsx), then the server's settings.
struct GeneralSettingsView: View {
  let model: AppModel
  @State private var workingShelf = ClientSettings.workingShelf
  @State private var notifications = ClientSettings.notifications
  @State private var grouping = ClientSettings.projectGrouping
  @AppStorage("sidebarProjectSortOrder") private var projectSortOrder = "updated_at"
  @AppStorage("timestampFormat") private var timestampFormat = "locale"
  @AppStorage("confirmThreadUnpin") private var confirmUnpin = false
  @AppStorage("confirmThreadArchive") private var confirmArchive = false
  @AppStorage("confirmThreadDelete") private var confirmDelete = true

  var body: some View {
    SettingsSection("This app") {
      SettingsRow("Project grouping", description: "Combine matching repositories across environments.") {
        Picker("Project grouping", selection: $grouping) {
          Text("Group by repository").tag("repository")
          Text("Group by repository path").tag("repository_path")
          Text("Keep separate").tag("separate")
        }
        .settingsPicker()
        .onChange(of: grouping) { _, value in
          ClientSettings.projectGrouping = value
          model.refreshSidebar()
        }
      }
      SettingsRow(
        "Project order", description: "Order of projects in the sidebar, its project picker, and the command palette."
      ) {
        Picker("Project order", selection: $projectSortOrder) {
          Text("Last user message").tag("updated_at")
          Text("Created at").tag("created_at")
          Text("Manual").tag("manual")
        }
        .settingsPicker()
        .onChange(of: projectSortOrder) { model.refreshSidebar() }
      }
      SettingsToggleRow(
        "Working section (beta)", description: "Group threads an agent is working on into a Working section.",
        isOn: $workingShelf
      )
      .onChange(of: workingShelf) { _, value in
        ClientSettings.workingShelf = value
        model.refreshSidebar()
      }
      SettingsToggleRow(
        "Thread notifications", description: "Notify when a thread completes or needs you.", isOn: $notifications
      )
      .onChange(of: notifications) { _, value in ClientSettings.notifications = value }
      SettingsRow("Time format", description: "System default follows your macOS clock preference.") {
        Picker("Time format", selection: $timestampFormat) {
          Text("System default").tag("locale")
          Text("12-hour").tag("12-hour")
          Text("24-hour").tag("24-hour")
        }
        .settingsPicker()
      }
    }
    SettingsSection("Confirmations") {
      SettingsToggleRow(
        "Unpin confirmation", description: "Ask before unpinning a thread from the pinned section.", isOn: $confirmUnpin)
      SettingsToggleRow(
        "Archive confirmation", description: "Ask before a thread is archived.", isOn: $confirmArchive)
      SettingsToggleRow(
        "Delete confirmation", description: "Ask before deleting a thread and its chat history.", isOn: $confirmDelete)
    }
    DesktopShellSettingsSections()
    GeneralServerSettingsSections(model: model)
    SettingsErrorRow(model: model)
  }
}

/// Appearance → Interface: the per-Mac layout options.
struct ClientInterfaceSettingsSection: View {
  private let themes = ThemeStore.shared
  @AppStorage("panelAnimationDurationMs") private var panelAnimationMs = 0

  var body: some View {
    SettingsSection("Interface") {
      SettingsRow("Chat width", description: "Set how wide messages and the composer can grow on large screens.") {
        Picker("Chat width", selection: Binding(get: { themes.chatWidth }, set: { themes.chatWidth = $0 })) {
          Text("Comfortable (default)").tag("comfortable")
          Text("Wide").tag("wide")
          Text("Full").tag("full")
        }
        .settingsPicker()
      }
    }
    SettingsSection("Motion") {
      SettingsRow("Panel animations", description: "Set how fast panels open and close.") {
        HStack(spacing: 10) {
          Text("\(panelAnimationMs) ms").font(Theme.Text.xs.monospacedDigit()).frame(minWidth: 52)
          Slider(
            value: Binding(get: { Double(panelAnimationMs) }, set: { panelAnimationMs = Int($0) }), in: 0...400, step: 25
          )
          .frame(width: 180)
          .accessibilityLabel("Panel animation duration")
        }
      }
    }
  }
}

/// Integrations → "Open pull requests in T3 Code" (IntegrationsSettings.tsx).
struct PullRequestLinksSettingRow: View {
  @AppStorage("pullRequestLinksOpenInApp") private var openInApp = true

  var body: some View {
    SettingsToggleRow(
      "Open pull requests in T3 Code",
      description:
        "Clicking a pull request link opens it in T3 Code. Turn off to open pull request links like any other link, on GitHub or your git host. Hold ⌘ to open one in the browser.",
      isOn: $openInApp)
  }
}

/// Sidebar actions that ask first when the matching confirmation setting is on.
struct ThreadActionConfirmation: Identifiable {
  let action: ThreadAction
  let title: String
  let environment: String
  let threadId: String
  var id: String { threadId }

  var verb: String {
    switch action {
    case .archive: "Archive"
    case .unpin: "Unpin"
    default: "Continue"
    }
  }

  /// Nil when the action runs without asking.
  static func needed(for action: ThreadAction, title: String, environment: String, threadId: String)
    -> ThreadActionConfirmation?
  {
    switch action {
    case .archive where ClientSettings.confirmThreadArchive, .unpin where ClientSettings.confirmThreadUnpin:
      ThreadActionConfirmation(action: action, title: title, environment: environment, threadId: threadId)
    default: nil
    }
  }
}
