import SwiftUI
import T3Core
import T3Net

/// Settings → Scheduled tasks (`scheduledTasks.*`).
struct ScheduledTasksView: View {
  let model: AppModel
  @State private var tasks: [JSON] = []
  @State private var editing: JSON?
  @State private var error: String?

  var body: some View {
    SettingsSection("Scheduled tasks") {
      SettingsGhostButton(icon: "plus", action: { editing = .object([:]) }) { Text("New task") }
    } content: {
      if tasks.isEmpty { SettingsRow("No scheduled tasks", description: "Prompts that run on a schedule or when a webhook is called.") }
      ForEach(tasks, id: \.id) { task in
        let id = task.id ?? ""
        SettingsRow(task["title"]?.string ?? "", description: Self.describe(task)) {
          SettingsIconButton(icon: "play", label: "Run now") { Task { await call("scheduledTasks.runNow", ["id": .string(id)]) } }
          SettingsIconButton(icon: "pencil", label: "Edit") { editing = task }
          SettingsIconButton(icon: "trash", label: "Delete", destructive: true) {
            Task { await call("scheduledTasks.delete", ["id": .string(id)]) }
          }
          SettingsSwitch(isOn: Binding(
            get: { task["enabled"]?.bool ?? false },
            set: { value in Task { await call("scheduledTasks.setEnabled", ["id": .string(id), "enabled": .bool(value)]) } }))
        }
      }
    }
    .task { await reload() }
    .sheet(item: Binding(get: { editing.map(EditingTask.init) }, set: { editing = $0?.task })) { item in
      ScheduledTaskForm(model: model, task: item.task) { saved in
        editing = nil
        if saved { Task { await reload() } }
      }
    }
    if let error { Text(error).font(Theme.Text.xs).foregroundStyle(Theme.error).padding(.horizontal, 16) }
  }

  private struct EditingTask: Identifiable {
    let task: JSON
    var id: String { task.id ?? "new" }
  }

  static func describe(_ task: JSON) -> String {
    let schedule = task["schedule"] ?? .null
    let trigger: String
    switch schedule["type"]?.string {
    case "interval": trigger = "Every \(Int((schedule["everyMs"]?.number ?? 0) / 60_000)) min"
    case "fixed_time": trigger = "At \(schedule["timeOfDay"]?.string ?? "")"
    case "webhook": trigger = "On webhook"
    default: trigger = "Unknown trigger"
    }
    let next = task["nextRunAt"]?.string.map { " · next \($0.prefix(16))" } ?? ""
    let last = task["lastRunStatus"]?.string.map { " · last \($0)" } ?? ""
    return trigger + next + last
  }

  private func reload() async {
    guard let connection = model.viewConnection else { return }
    tasks = (try? await connection.call("scheduledTasks.list", payload: [:]))?["tasks"]?.array ?? []
  }

  private func call(_ method: String, _ payload: [String: JSON]) async {
    guard let connection = model.viewConnection else { return }
    do {
      _ = try await connection.call(method, payload: .object(payload))
      error = nil
    } catch {
      self.error = "\(error)"
    }
    await reload()
  }
}

struct ScheduledTaskForm: View {
  let model: AppModel
  let task: JSON
  let done: (Bool) -> Void
  @State private var title = ""
  @State private var prompt = ""
  @State private var projectId = ""
  @State private var trigger = "interval"
  @State private var minutes = 60
  @State private var timeOfDay = "09:00"
  @State private var weekdays: Set<Int> = []
  @State private var error: String?

  var body: some View {
    Form {
      TextField("Title", text: $title)
      TextField("Prompt", text: $prompt, axis: .vertical).lineLimit(3...8)
      Picker("Project", selection: $projectId) {
        ForEach(model.sections) { Text($0.title).tag($0.id) }
      }
      Picker("Trigger", selection: $trigger) {
        Text("Interval").tag("interval")
        Text("Time of day").tag("fixed_time")
        Text("Webhook").tag("webhook")
      }
      if trigger == "interval" {
        Stepper("Every \(minutes) minutes", value: $minutes, in: 1...10_080)
      } else if trigger == "fixed_time" {
        TextField("Time (HH:MM)", text: $timeOfDay)
        HStack {
          ForEach(0..<7, id: \.self) { day in
            Toggle(Calendar.current.veryShortWeekdaySymbols[day], isOn: Binding(
              get: { weekdays.contains(day) }, set: { if $0 { weekdays.insert(day) } else { weekdays.remove(day) } }))
            .toggleStyle(.button)
          }
        }
        Text(weekdays.isEmpty ? "Every day" : "On the selected days").font(.caption).foregroundStyle(.secondary)
      } else {
        Text("The server shows the webhook URL after you save.").font(.caption).foregroundStyle(.secondary)
      }
      if let error { Text(error).foregroundStyle(.red).font(.caption) }
      HStack {
        Button("Cancel") { done(false) }
        Spacer()
        Button("Save") { Task { await save() } }
          .keyboardShortcut(.defaultAction)
          .disabled(title.isEmpty || prompt.isEmpty || projectId.isEmpty)
      }
    }
    .formStyle(.grouped)
    .frame(width: 480)
    .onAppear(perform: load)
  }

  private func load() {
    title = task["title"]?.string ?? ""
    prompt = task["prompt"]?.string ?? ""
    projectId = task["projectId"]?.string ?? model.sections.first?.id ?? ""
    let schedule = task["schedule"] ?? .null
    trigger = schedule["type"]?.string ?? "interval"
    minutes = Int((schedule["everyMs"]?.number ?? 3_600_000) / 60_000)
    timeOfDay = schedule["timeOfDay"]?.string ?? "09:00"
    weekdays = Set((schedule["weekdays"]?.array ?? []).compactMap { $0.number.map(Int.init) })
  }

  private func save() async {
    guard let connection = model.viewConnection else { return }
    let schedule: JSON
    switch trigger {
    case "interval": schedule = ["type": "interval", "everyMs": .number(Double(minutes * 60_000))]
    case "fixed_time":
      var fixed: [String: JSON] = ["type": "fixed_time", "timeOfDay": .string(timeOfDay)]
      if !weekdays.isEmpty { fixed["weekdays"] = .array(weekdays.sorted().map { .number(Double($0)) }) }
      schedule = .object(fixed)
    default: schedule = ["type": "webhook"]
    }
    let settings = ComposerSettings.defaults(model.newThreadDefaults(projectId: projectId), providers: model.providers)
    var input: [String: JSON] = [
      "title": .string(title), "prompt": .string(prompt), "enabled": task["enabled"] ?? true, "schedule": schedule,
      "projectId": .string(projectId), "workspaceStrategy": task["workspaceStrategy"] ?? ["type": "root"],
      "modelSelection": task["modelSelection"] ?? settings.modelSelection,
      "runtimeMode": task["runtimeMode"] ?? .string(settings.runtimeMode),
      "interactionMode": task["interactionMode"] ?? "default",
      "createdBy": "user", "creationSource": "web",
    ]
    if let id = task.id {
      input["id"] = .string(id)
      input["requireExisting"] = true
    }
    do {
      _ = try await connection.call("scheduledTasks.upsert", payload: .object(input))
      done(true)
    } catch {
      self.error = "\(error)"
    }
  }
}
