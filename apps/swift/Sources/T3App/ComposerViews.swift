import AppKit
import SwiftUI
import T3Core
import T3Net
import UniformTypeIdentifiers

struct ComposerView: View {
  let settings: ComposerSettings?
  let providers: [ProviderOption]
  let running: Bool
  var assist = ComposerAssist()
  let onSend: (String, [ImageDraft]) -> Void
  var onQueue: ((String) -> Void)? = nil
  let onStop: () -> Void
  let onModelSelection: (JSON) -> Void
  let onRuntimeMode: (String) -> Void
  let onInteractionMode: (String) -> Void
  @State private var draft = ""
  @State private var images: [ImageDraft] = []
  @State private var rejected: String?
  @State private var suggestions: [ComposerSuggestion] = []
  @State private var pasteMonitor: Any?
  @Environment(\.keybindings) private var bindings
  @State private var selected = 0
  @State private var corpus: [String] = []
  @State private var showingHistory = false
  @State private var historyQuery = ""

  private var completion: String? {
    ComposerTokens.activeToken(draft) == nil ? ComposerTokens.completion(corpus, typed: draft) : nil
  }

  private var canSend: Bool {
    !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !images.isEmpty
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      if !images.isEmpty || rejected != nil {
        ScrollView(.horizontal) {
          HStack(spacing: 6) {
            ForEach(images) { image in
              HStack(spacing: 4) {
                if image.isImage, let preview = NSImage(data: image.data) {
                  Image(nsImage: preview).resizable().scaledToFill().frame(width: 28, height: 28)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                }
                Text(image.name).lineLimit(1).font(.caption)
                Button { images.removeAll { $0.id == image.id } } label: { Image(systemName: "xmark.circle.fill") }
                  .buttonStyle(.borderless)
              }
              .padding(4)
              .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
            }
            if let rejected { Text(rejected).font(.caption).foregroundStyle(.red) }
          }
        }
      }
      if !suggestions.isEmpty {
        VStack(alignment: .leading, spacing: 0) {
          ForEach(Array(suggestions.prefix(8).enumerated()), id: \.element.id) { index, suggestion in
            Button { accept(suggestion) } label: {
              HStack {
                Text(suggestion.label).font(.callout.monospaced()).lineLimit(1)
                Text(suggestion.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
              }
              .padding(.horizontal, 8).padding(.vertical, 3)
              .background(index == selected ? Color.accentColor.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 4))
            }
            .buttonStyle(.plain)
          }
        }
        .padding(4)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
      }
      TextField("Ask anything", text: $draft, axis: .vertical)
        .textFieldStyle(.plain)
        .lineLimit(1...10)
        .onSubmit(send)
        .onKeyPress(.tab) {
          if let suggestion = suggestions[safe: selected] {
            accept(suggestion)
            return .handled
          }
          if let completion {
            draft += completion
            return .handled
          }
          return .ignored
        }
        .onKeyPress(.downArrow) {
          guard !suggestions.isEmpty else { return .ignored }
          selected = min(selected + 1, min(suggestions.count, 8) - 1)
          return .handled
        }
        .onKeyPress(.upArrow) {
          guard !suggestions.isEmpty else { return .ignored }
          selected = max(selected - 1, 0)
          return .handled
        }
        .onKeyPress(.escape) {
          guard !suggestions.isEmpty else { return .ignored }
          suggestions = []
          return .handled
        }
      if let completion {
        Text("Tab: …\(completion)").font(.caption).foregroundStyle(.tertiary).lineLimit(1)
      }
      HStack(spacing: 10) {
        Button { pickImages() } label: { Image(systemName: "paperclip") }
          .buttonStyle(.borderless)
          .help("Attach files or images (or drop or paste them here)")
        if let settings {
          Menu(settings.label(in: providers)) {
            ForEach(providers) { provider in
              Menu(provider.ready ? provider.name : "\(provider.name) (unavailable)") {
                ForEach(provider.models) { model in
                  Button {
                    onModelSelection(["instanceId": .string(provider.id), "model": .string(model.id)])
                  } label: {
                    if provider.id == settings.instanceId, model.id == settings.model {
                      Label(model.name, systemImage: "checkmark")
                    } else {
                      Text(model.name)
                    }
                  }
                }
              }
              .disabled(!provider.ready)
            }
          }
          .menuStyle(.borderlessButton)
          .fixedSize()
          let descriptors = settings.descriptors(in: providers)
          if !descriptors.isEmpty {
            Menu {
              ForEach(descriptors) { descriptor in
                if let choices = descriptor.choices {
                  Picker(
                    descriptor.label,
                    selection: Binding(
                      get: { settings.value(of: descriptor).string ?? "" },
                      set: { onModelSelection(settings.setting(option: descriptor.id, to: .string($0))) })
                  ) {
                    ForEach(choices, id: \.id) { Text($0.label).tag($0.id) }
                  }
                } else {
                  Toggle(
                    descriptor.label,
                    isOn: Binding(
                      get: { settings.value(of: descriptor).bool ?? false },
                      set: { onModelSelection(settings.setting(option: descriptor.id, to: .bool($0))) }))
                }
              }
            } label: {
              Image(systemName: "slider.horizontal.3")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Model options")
          }
          Picker("Access", selection: Binding(get: { settings.runtimeMode }, set: onRuntimeMode)) {
            ForEach(ComposerSettings.runtimeModes, id: \.id) { Text($0.label).tag($0.id) }
          }
          .pickerStyle(.menu)
          .labelsHidden()
          .fixedSize()
          Toggle(
            "Plan",
            isOn: Binding(
              get: { settings.interactionMode == "plan" },
              set: { onInteractionMode($0 ? "plan" : "default") })
          )
          .toggleStyle(.button)
        }
        Spacer()
        if running {
          Button("Stop", action: onStop).help("Stop (Thread menu)")
          if let onQueue {
            Button("Queue") {
              let text = draft
              guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
              draft = ""
              onQueue(text)
            }
            .keyboardShortcut(.return, modifiers: [.command, .option])
            .help("Send after the current turn (⌥⌘↩)")
            .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
          }
        }
        Button("Send", action: send)
          .keyboardShortcut(.return, modifiers: .command)
          .disabled(!canSend)
      }
      .controlSize(.small)
    }
    .padding(12)
    .task(id: draft) { await updateSuggestions() }
    .onAppear {
      pasteMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
        guard event.modifierFlags.contains(.command), event.charactersIgnoringModifiers == "v",
          NSApp.keyWindow?.firstResponder is NSTextView, pasteAttachments()
        else { return event }
        return nil
      }
    }
    .onDisappear {
      if let pasteMonitor { NSEvent.removeMonitor(pasteMonitor) }
      pasteMonitor = nil
    }
    .task { corpus = await assist.recentPrompts() }
    .background {
      Button("") { showingHistory = true }
        .shortcut("composer.searchPromptHistory", bindings, fallback: KeyboardShortcut("r", modifiers: .control)).hidden()
    }
    .popover(isPresented: $showingHistory) {
      VStack(alignment: .leading, spacing: 6) {
        TextField("Search past prompts", text: $historyQuery).textFieldStyle(.roundedBorder)
        List(ComposerTokens.search(corpus, query: historyQuery, limit: 30), id: \.self) { prompt in
          Button {
            draft = prompt
            showingHistory = false
          } label: { Text(prompt).lineLimit(2) }
          .buttonStyle(.plain)
        }
      }
      .padding(10)
      .frame(width: 460, height: 340)
    }
    .onDrop(of: [.fileURL], isTargeted: nil) { providers in
      for provider in providers {
        _ = provider.loadObject(ofClass: URL.self) { url, _ in
          guard let url else { return }
          Task { @MainActor in add(url) }
        }
      }
      return true
    }
  }

  private func accept(_ suggestion: ComposerSuggestion) {
    guard let token = ComposerTokens.activeToken(draft) else { return }
    draft.replaceSubrange(token.range, with: suggestion.insert)
    suggestions = []
    selected = 0
  }

  private func updateSuggestions() async {
    guard let token = ComposerTokens.activeToken(draft) else {
      suggestions = []
      return
    }
    let query = token.query.lowercased()
    let provider = providers.first { $0.id == settings?.instanceId }
    var next: [ComposerSuggestion] = []
    switch token.sigil {
    case "@":
      try? await Task.sleep(for: .milliseconds(120))
      if Task.isCancelled { return }
      next = await assist.searchFiles(token.query).map {
        ComposerSuggestion(id: $0, label: $0, detail: "", insert: ComposerTokens.mention($0))
      }
    case "$":
      next = (provider?.skills ?? []).filter { query.isEmpty || $0.name.lowercased().contains(query) }.map {
        ComposerSuggestion(id: $0.name, label: "$\($0.name)", detail: $0.detail, insert: "$\($0.name) ")
      }
    default:
      next = (provider?.commands ?? []).filter { query.isEmpty || $0.name.lowercased().hasPrefix(query) }.map {
        ComposerSuggestion(id: $0.name, label: "/\($0.name)", detail: $0.detail, insert: "/\($0.name) ")
      }
    }
    if Task.isCancelled { return }
    suggestions = next
    selected = 0
  }

  private func add(_ url: URL) {
    if let image = ImageDraft(url: url) {
      images.append(image)
      rejected = nil
    } else {
      rejected = "\(url.lastPathComponent) is too large (images ≤10 MB, files ≤50 MB)"
    }
  }

  private func pickImages() {
    let panel = NSOpenPanel()
    panel.allowsMultipleSelection = true
    panel.allowedContentTypes = [.item]
    if panel.runModal() == .OK { panel.urls.forEach(add) }
  }

  /// ⌘V with an image or files on the clipboard attaches them; text pastes as usual.
  private func pasteAttachments() -> Bool {
    let board = NSPasteboard.general
    if let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
      !urls.isEmpty
    {
      urls.forEach(add)
      return true
    }
    guard board.string(forType: .string) == nil else { return false }
    if let png = board.data(forType: .png) {
      images.append(ImageDraft(name: "Pasted image.png", mimeType: "image/png", data: png))
      return true
    }
    if let tiff = board.data(forType: .tiff), let rep = NSBitmapImageRep(data: tiff),
      let png = rep.representation(using: .png, properties: [:])
    {
      images.append(ImageDraft(name: "Pasted image.png", mimeType: "image/png", data: png))
      return true
    }
    return false
  }

  private func send() {
    guard canSend else { return }
    let (text, attached) = (draft, images)
    draft = ""
    images = []
    rejected = nil
    onSend(text, attached)
  }
}

struct PendingRequestView: View {
  let request: PendingRequest
  let thread: ThreadModel
  @State private var selections: [String: Set<String>] = [:]
  @State private var custom: [String: String] = [:]

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      switch request.kind {
      case .approval(let kind, let prompt, let options):
        Label(Self.title(kind), systemImage: "hand.raised").font(.headline)
        Text(prompt).font(.callout.monospaced()).textSelection(.enabled).lineLimit(12)
        HStack {
          ForEach(options) { option in
            Button(option.label) { Task { await thread.respond(to: request.id, decision: option.decision) } }
              .buttonStyle(.bordered)
              .tint(option.decision == "decline" || option.decision == "cancel" ? .red : nil)
          }
        }
      case .input(let questions):
        Label("The agent has a question", systemImage: "questionmark.bubble").font(.headline)
        ForEach(questions) { question in
          VStack(alignment: .leading, spacing: 6) {
            Text(question.header).font(.subheadline.bold())
            Text(question.question).font(.callout)
            ForEach(question.options) { option in
              Toggle(isOn: binding(question, option.value)) {
                VStack(alignment: .leading) {
                  Text(option.label)
                  if !option.description.isEmpty {
                    Text(option.description).font(.caption).foregroundStyle(.secondary)
                  }
                }
              }
              .toggleStyle(.checkbox)
            }
            if question.allowCustomAnswer {
              TextField("Other answer", text: Binding(get: { custom[question.id] ?? "" }, set: { custom[question.id] = $0 }))
                .textFieldStyle(.roundedBorder)
            }
          }
        }
        HStack {
          Button("Submit") { Task { await submit(questions) } }
            .buttonStyle(.borderedProminent)
            .disabled(answers(questions) == nil)
          Button("Dismiss") { Task { await thread.dismiss(request: request.id) } }
        }
      }
    }
    .padding(12)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(.yellow.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    .padding(.horizontal, 12)
    .padding(.top, 8)
  }

  static func title(_ kind: String) -> String {
    switch kind {
    case "command": "Run this command?"
    case "file-change": "Apply these file changes?"
    case "file-read": "Read this file?"
    default: "Permission requested"
    }
  }

  private func binding(_ question: PendingRequest.Question, _ value: String) -> Binding<Bool> {
    Binding(
      get: { selections[question.id]?.contains(value) == true },
      set: { on in
        var set = question.multiSelect ? selections[question.id] ?? [] : []
        if on { set.insert(value) } else { set.remove(value) }
        selections[question.id] = set
        if on { custom[question.id] = "" }
      })
  }

  /// apps/web/src/pendingUserInput.ts `resolvePendingUserInputAnswer`: free
  /// text wins, then selected option values; every question needs an answer.
  private func answers(_ questions: [PendingRequest.Question]) -> [String: JSON]? {
    var result: [String: JSON] = [:]
    for question in questions {
      let text = (custom[question.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let picked = question.options.map(\.value).filter { selections[question.id]?.contains($0) == true }
      if question.allowCustomAnswer, !text.isEmpty {
        result[question.id] = .string(text)
      } else if question.multiSelect, !picked.isEmpty {
        result[question.id] = .array(picked.map(JSON.string))
      } else if let first = picked.first {
        result[question.id] = .string(first)
      } else {
        return nil
      }
    }
    return result
  }

  private func submit(_ questions: [PendingRequest.Question]) async {
    guard let answers = answers(questions) else { return }
    await thread.answer(request: request.id, answers: answers)
  }
}

/// Messages waiting behind the active turn (QueuedRunsControl.tsx).
struct QueueView: View {
  let thread: ThreadModel
  @State private var editing: String?
  @State private var editText = ""

  var body: some View {
    let queue = thread.queue
    VStack(alignment: .leading, spacing: 6) {
      HStack {
        Label("Queued (\(queue.queued.count))", systemImage: "text.line.last.and.arrowtriangle.forward")
          .font(.subheadline.bold())
        Spacer()
        if queue.isHeld {
          Text("Paused").foregroundStyle(.orange).font(.caption)
          Button("Resume") { Task { await thread.resumeQueue() } }
        }
      }
      ForEach(Array(queue.queued.enumerated()), id: \.element.id) { index, entry in
        HStack(alignment: .top, spacing: 6) {
          if editing == entry.runId {
            TextField("Message", text: $editText, axis: .vertical)
              .textFieldStyle(.roundedBorder)
              .lineLimit(1...6)
            Button("Save") {
              let text = editText
              editing = nil
              Task { await thread.editQueued(entry.runId, text: text) }
            }
            Button("Cancel") { editing = nil }
          } else {
            Text(entry.text).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
            if queue.canReorder {
              Button { Task { await thread.moveQueued(entry.runId, before: index > 0 ? queue.queued[index - 1].runId : nil) } } label: {
                Image(systemName: "arrow.up")
              }
              .disabled(index == 0)
              .help("Move up")
              Button {
                Task { await thread.moveQueued(entry.runId, before: index + 2 < queue.queued.count ? queue.queued[index + 2].runId : nil) }
              } label: {
                Image(systemName: "arrow.down")
              }
              .disabled(index == queue.queued.count - 1)
              .help("Move down")
            }
            if queue.canPromoteToSteer {
              Button("Steer now") { Task { await thread.promoteQueued(entry.runId) } }
            }
            Button("Edit") {
              editText = entry.text
              editing = entry.runId
            }
            Button(role: .destructive) { Task { await thread.cancelQueued(entry.runId) } } label: {
              Image(systemName: "xmark")
            }
            .help("Remove from queue")
          }
        }
        .buttonStyle(.borderless)
        .font(.callout)
      }
    }
    .padding(10)
    .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
    .padding(.horizontal, 12)
    .padding(.top, 8)
  }
}

/// An attachment on a sent message: a thumbnail for images, a chip for files.
struct AttachmentThumb: View {
  let attachment: AttachmentRef
  @Environment(\.rpcConnection) private var connection
  @State private var image: NSImage?

  var body: some View {
    Group {
      if attachment.isImage {
        if let image {
          Image(nsImage: image).resizable().scaledToFill()
        } else {
          Rectangle().fill(.quaternary)
        }
      } else {
        Label(attachment.name, systemImage: "doc").font(.caption).lineLimit(1).padding(6)
      }
    }
    .frame(width: attachment.isImage ? 96 : nil, height: attachment.isImage ? 72 : nil)
    .clipShape(RoundedRectangle(cornerRadius: 6))
    .background(.quaternary.opacity(attachment.isImage ? 0 : 0.6), in: RoundedRectangle(cornerRadius: 6))
    .help(attachment.name)
    .task {
      guard attachment.isImage, image == nil, let connection else { return }
      image = await AttachmentImages.image(id: attachment.id, name: attachment.name, mimeType: attachment.mimeType, connection: connection)
    }
  }
}
