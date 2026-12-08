import AppKit
import ImageIO
import SwiftUI
import T3Core
import T3Net
import UniformTypeIdentifiers

/// ChatComposer.tsx: a floating card in the transcript lane with the prompt on
/// top and the model, traits and access pills, attach and send below.
struct ComposerView: View {
  /// The full pill row's width, last seen uncompacted, and whether it now
  /// shows icons only because the composer is narrower than that.
  @State private var fullPillsWidth: CGFloat = 0
  @State private var compactPills = false
  let settings: ComposerSettings?
  let providers: [ProviderOption]
  let running: Bool
  /// The last run's model selection, for the pending context handoff divider.
  var handoffFrom: JSON? = nil
  var assist = ComposerAssist()
  /// This thread's recent prompts, newest first: the project list is fetched
  /// at most once a minute and misses what was just sent.
  var threadPrompts: [String] = []
  /// Answers false when nothing was sent; the composer then gets the prompt back.
  let onSend: (String, [ImageDraft], ThreadCommands.Delivery) async -> Bool
  /// A draft's `composer.sendBackground`: start the thread, stay on a new draft.
  var onSendBackground: ((String, [ImageDraft]) async -> Bool)? = nil
  let onStop: () -> Void
  let onModelSelection: (JSON) -> Void
  let onRuntimeMode: (String) -> Void
  let onInteractionMode: (String) -> Void
  @State private var draft = ""
  @State private var images: [ImageDraft] = []
  /// Quoted spans of assistant messages, sent ahead of the text (AssistantCitationChip).
  @State private var citations: [AssistantCitation] = []
  @State private var rejected: String?
  @State private var suggestions: [ComposerSuggestion] = []
  @State private var pasteMonitor: Any?
  @State private var windowAnchor = WindowAnchor()
  @Environment(\.colorScheme) private var colorScheme
  @FocusState private var focused: Bool
  @State private var selected = 0
  @State private var projectPrompts: [String] = []
  @State private var showingHistory = false
  @State private var historyQuery = ""
  @State private var stash = PromptStash()
  @State private var showingStash = false
  @Environment(\.rpcConnection) private var connection
  @Environment(\.environmentConnected) private var connected

  static let placeholder = "Ask anything, @tag files/folders, $use skills, or / for commands"

  /// composerPromptSuggestions.ts `buildPromptSuggestionCorpus`: past prompts, newest first, each once.
  private var corpus: [String] {
    var seen = Set<String>()
    return (threadPrompts + projectPrompts).filter { !$0.isEmpty && seen.insert($0).inserted }
  }

  private var completion: String? {
    ComposerTokens.activeToken(draft) == nil ? ComposerTokens.completion(corpus, typed: draft) : nil
  }

  private var hasText: Bool { !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
  /// False while the server is unreachable: typing goes on, sending waits.
  var canSubmit = true
  /// The reader scrolled back from the latest message.
  var resting = false
  /// ChatComposer's resting layout: an empty, unfocused composer shrinks to one
  /// row while the reader is scrolled back, and grows again at the bottom or on a click.
  private var collapsed: Bool {
    resting && !focused && draft.isEmpty && images.isEmpty && citations.isEmpty && rejected == nil
  }
  private var canSend: Bool { canSubmit && (hasText || !images.isEmpty || !citations.isEmpty) }

  private var handoff: PendingHandoff? {
    settings.flatMap { PendingHandoff(from: handoffFrom, to: $0.modelSelection, providers: providers) }
  }

  /// The text field keeps the `onSubmit` action from when it took focus, so
  /// Enter would see a stale `running`, `connected` and `onSend`. It goes
  /// through the latest composer value instead.
  @MainActor private final class Latest {
    var composer: ComposerView?
  }

  @State private var latest = Latest()

  var body: some View {
    let _ = latest.composer = self
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: Zoom.px(8)) {
        VStack(alignment: .leading, spacing: Zoom.px(12)) {
          if !citations.isEmpty { citationStrip }
        if !images.isEmpty || rejected != nil { attachmentStrip }
          editor
        }
        if collapsed {
          attachButton
          primaryAction
        }
      }
      .padding(.leading, Zoom.px(16))
      .padding(.trailing, Zoom.px(collapsed ? 10 : 16))
      .padding(.top, Zoom.px(collapsed ? 8 : 16))
      .padding(.bottom, Zoom.px(8))
      .contentShape(Rectangle())
      .onTapGesture { focused = true }
      // A browser panel element pick (PreviewCapture.swift).
      .onReceive(NotificationCenter.default.publisher(for: .composerCite)) { note in
        guard let citation = note.userInfo?["citation"] as? AssistantCitation, !citations.contains(citation) else { return }
        citations.append(citation)
        focused = true
      }
      .onReceive(NotificationCenter.default.publisher(for: .composerInsert)) { note in
        let text = note.userInfo?["text"] as? String ?? ""
        draft += (draft.isEmpty || draft.hasSuffix("\n") ? "" : "\n") + text
        images += note.userInfo?["images"] as? [ImageDraft] ?? []
        focused = true
      }
      if !collapsed { footer }
    }
    .animation(.snappy(duration: 0.18), value: collapsed)
    .modifier(ComposerSurface(dark: colorScheme == .dark))
    .overlay(alignment: .topLeading) {
      if !suggestions.isEmpty {
        suggestionMenu.alignmentGuide(.top) { $0[.bottom] + 8 }
      }
    }
    .safeAreaInset(edge: .top, alignment: .trailing, spacing: -1) {
      if !stash.entries.isEmpty {
        StashBadge(count: stash.entries.count) { showingStash.toggle() }
          .padding(.trailing, Zoom.px(16))
          .popover(isPresented: $showingStash, arrowEdge: .top) {
            StashMenu(stash: stash, restore: restoreStash) { entry in
              Task { if let connection { await stash.delete(entry.id, connection: connection) } }
            }
          }
      }
    }
    .safeAreaInset(edge: .top, spacing: Zoom.px(8)) {
      if let handoff { HandoffDivider(handoff: handoff, providers: providers) }
    }
    .frame(maxWidth: Theme.chatContentMaxWidth)
    .padding(.horizontal, Zoom.px(16))
    .padding(.top, Zoom.px(4))
    .padding(.bottom, Zoom.px(12))
    .frame(maxWidth: .infinity)
    .shortcutAnchor("composer")
    .shortcutHandlers(handlers)
    .task(id: draft) { await updateSuggestions() }
    .background(windowAnchor)
    .onAppear {
      guard pasteMonitor == nil else { return }
      // Only this composer's own focused field: other text fields and other windows paste normally.
      pasteMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
        guard focused, event.modifierFlags.contains(.command), event.charactersIgnoringModifiers == "v",
          let window = event.window, window === windowAnchor.window, window.firstResponder is NSTextView,
          pasteAttachments()
        else { return event }
        return nil
      }
    }
    .onDisappear {
      if let pasteMonitor { NSEvent.removeMonitor(pasteMonitor) }
      pasteMonitor = nil
      // The stored composer holds this box through its own `@State`.
      latest.composer = nil
    }
    .task(id: focused) { if focused { projectPrompts = await assist.recentPrompts() } }
    .onAppear(perform: takeInbox)
    .onReceive(NotificationCenter.default.publisher(for: .composerInbox)) { _ in takeInbox() }
    .task { if let connection { await stash.run(connection) } }
    .popover(isPresented: $showingHistory) {
      VStack(alignment: .leading, spacing: Zoom.px(6)) {
        TextField("Search past prompts", text: $historyQuery).textFieldStyle(.roundedBorder)
        List(ComposerTokens.search(corpus, query: historyQuery, limit: 30), id: \.self) { prompt in
          Button {
            draft = prompt
            showingHistory = false
          } label: { Text(prompt).lineLimit(2) }
          .buttonStyle(.plain)
        }
      }
      .padding(Zoom.px(10))
      .frame(width: Zoom.px(460), height: Zoom.px(340))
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

  private var footer: some View {
    HStack(spacing: Zoom.px(8)) {
      if let settings {
        let controls = ComposerControls(
          settings: settings, providers: providers, onModelSelection: onModelSelection,
          onRuntimeMode: onRuntimeMode, onInteractionMode: onInteractionMode
        )
        .equatable()
        // Fixed-size pills would set the window's minimum width; when they
        // don't fit (narrow window, high zoom) they drop to icons, then clip.
        // A width check, not ViewThatFits: that measured both rows on every
        // frame of the sidebar slide and made it stutter.
        controls
          .environment(\.compactComposerPills, compactPills)
          .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            if !compactPills { fullPillsWidth = width }
          }
          .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
          .onGeometryChange(for: Bool.self) { $0.size.width < fullPillsWidth } action: { compactPills = $0 }
          .clipped()
          // Ahead of the equally flexible Spacer, which would otherwise take half the free width.
          .layoutPriority(1)
      }
      Spacer(minLength: 0)
      attachButton
      primaryAction
    }
    .padding(.leading, Zoom.px(8))
    .padding(.trailing, Zoom.px(16))
    .padding(.bottom, Zoom.px(16))
  }

  private var attachButton: some View {
    Button { pickImages() } label: {
      Image(systemName: "paperclip").font(.scaled(14))
    }
    .buttonStyle(ComposerIconStyle())
    .help("Attach files or images (or drop or paste them here)")
    .accessibilityLabel("Attach files")
  }

  private var editor: some View {
    ZStack(alignment: .topLeading) {
      // ComposerPromptEditor's inline completion: the rest of a past prompt
      // as ghost text after the draft. The draft is laid out invisibly
      // underneath so the ghost starts where the typed text ends and wraps
      // with it, and the field grows to fit it.
      if focused, let completion {
        (Text(draft).foregroundColor(.clear) + Text(completion).foregroundColor(Theme.mutedForeground))
          .font(Theme.Text.base)
          .lineSpacing(Zoom.px(5))
          .lineLimit(10)
          .frame(maxWidth: .infinity, alignment: .leading)
          .allowsHitTesting(false)
          .accessibilityHidden(true)
      }
      field
    }
  }

  private var field: some View {
    // macOS draws a TextField prompt in the primary color, so the placeholder is an overlay.
    TextField("Message", text: $draft, prompt: Text(""), axis: .vertical)
      .textFieldStyle(.plain)
      .overlay(alignment: .topLeading) {
        if draft.isEmpty {
          Text(Self.placeholder).font(Theme.Text.base).foregroundStyle(Theme.mutedForeground).allowsHitTesting(false)
        }
      }
      .font(Theme.Text.base)
      .lineSpacing(Zoom.px(5))
      .lineLimit(collapsed ? 1...1 : 3...10)
      .focused($focused)
      .onSubmit { [latest] in latest.composer?.send() }
      // Shift-Return breaks the line at the caret, as on the web; plain Return still sends.
      .onKeyPress(.return, phases: .down) { press in
        guard press.modifiers.contains(.shift) else { return .ignored }
        NSApp.sendAction(#selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)), to: nil, from: nil)
        return .handled
      }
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
  }

  private var attachmentStrip: some View {
    ScrollView(.horizontal, showsIndicators: false) {
      HStack(spacing: Zoom.px(8)) {
        ForEach(images) { image in
          DraftAttachmentView(draft: image) { images.removeAll { $0.id == image.id } }
        }
        if let rejected { Text(rejected).font(Theme.Text.xs).foregroundStyle(Theme.error) }
      }
    }
  }

  /// ComposerCommandMenu.tsx: floats above the card.
  private var suggestionMenu: some View {
    VStack(alignment: .leading, spacing: 0) {
      ForEach(Array(suggestions.prefix(8).enumerated()), id: \.element.id) { index, suggestion in
        Button { accept(suggestion) } label: {
          HStack(spacing: Zoom.px(8)) {
            Text(suggestion.label).font(Theme.Text.sm).foregroundStyle(Theme.foreground).lineLimit(1)
            Text(suggestion.detail).font(Theme.Text.xs).foregroundStyle(Theme.mutedForeground).lineLimit(1)
            Spacer(minLength: 0)
          }
          .padding(.horizontal, Zoom.px(8))
          .frame(height: Zoom.px(28))
          .background(index == selected ? Theme.accent : .clear, in: RoundedRectangle(cornerRadius: Theme.radiusSmall))
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
      }
    }
    .padding(Zoom.px(4))
    .glassCard(cornerRadius: Theme.radius + 2)
  }

  /// composerDispatch.ts `resolveComposerDispatchMode`: idle sends start a
  /// turn; while running the follow-up behavior applies, or its opposite.
  private func delivery(alternate: Bool) -> ThreadCommands.Delivery {
    guard running else { return .auto }
    let preferred = ClientSettings.followUpBehavior
    guard alternate else { return preferred }
    return preferred == .queue ? .steer : .queue
  }

  /// ComposerPrimaryActions.tsx: stop while running with nothing typed, else
  /// send, queue or steer. Disabled while the environment is disconnected,
  /// so the prompt stays here until it reconnects.
  @ViewBuilder private var primaryAction: some View {
    if running, !canSend {
      Button(action: onStop) {
        RoundedRectangle(cornerRadius: 1.5).frame(width: Zoom.px(8), height: Zoom.px(8))
      }
      .buttonStyle(ComposerCircleStyle(fill: Theme.error))
      .help("Interrupt")
      .accessibilityLabel("Stop")
    } else {
      let mode = delivery(alternate: false)
      let label = !connected ? "Environment disconnected"
        : mode == .queue ? "Queue message" : mode == .steer ? "Steer message" : "Submit message"
      let icon = !connected ? "wifi.slash"
        : mode == .queue ? "text.badge.plus" : mode == .steer ? "arrow.turn.up.right" : "arrow.up"
      Button {
        // ComposerPrimaryActions.tsx: a ⌘-click does the alternate action.
        let event = NSApp.currentEvent
        send(alternate: running && event?.type == .leftMouseUp && event?.modifierFlags.contains(.command) == true)
      } label: {
        Image(systemName: icon).font(.scaled(13, weight: .bold))
      }
      .buttonStyle(ComposerCircleStyle(fill: Theme.primary))
      .keyboardShortcut(.return, modifiers: .command)
      .disabled(!canSend || !connected)
      .accessibilityLabel(label)
      .help(running && connected ? runningHelp(mode) : label)
    }
  }

  private func runningHelp(_ mode: ThreadCommands.Delivery) -> String {
    let alternate = mode == .queue ? "steer" : "queue"
    let shortcut = Shortcuts.shared.label("composer.sendAlternate", when: ["composerFocus", "turnRunning"])
    return "Click to \(mode.rawValue), ⌘-click\(shortcut.map { " or \($0)" } ?? "") to \(alternate)"
  }

  /// ChatComposer.tsx `stashCurrentPrompt`: saves and clears the typed prompt;
  /// with nothing typed it restores a lone saved prompt or opens the list.
  private func stashDraft() {
    Debug.trace("stash shortcut with \(draft.count) characters")
    let prompt = draft.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let connection else { return }
    guard !prompt.isEmpty else {
      if stash.entries.count == 1 { restoreStash(stash.entries[0]) } else { showingStash.toggle() }
      return
    }
    Task { if await stash.save(prompt, connection: connection) { draft = "" } }
  }

  private func restoreStash(_ entry: PromptStash.Entry) {
    showingStash = false
    guard let connection else { return }
    Task {
      guard let prompt = await stash.prompt(entry.id, connection: connection), !prompt.isEmpty else { return }
      let current = draft.trimmingCharacters(in: .whitespacesAndNewlines)
      draft = current.isEmpty ? prompt : current + "\n\n" + prompt
      focused = true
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
      next = (provider?.skills ?? []).filter { query.isEmpty || $0.name.localizedStandardContains(query) }.map {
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
    // As on the web, an image wins over the text beside it (a browser's or
    // Slack's "Copy Image" adds its URL). A document app's copy carries rich
    // text too, and its picture of the selection is not what the user meant.
    let document = board.types?.contains { $0 == .rtf || $0 == .rtfd } == true && board.string(forType: .string) != nil
    guard !document else { return false }
    let png =
      board.data(forType: .png)
      ?? [.tiff, NSPasteboard.PasteboardType("public.jpeg")].lazy.compactMap { board.data(forType: $0) }.first
      .flatMap(NSBitmapImageRep.init(data:))?.representation(using: .png, properties: [:])
    guard let png else { return false }
    images.append(ImageDraft(name: "Pasted image.png", mimeType: "image/png", data: png))
    return true
  }

  private func takeInbox() {
    guard let inbox = ComposerInbox.take() else { return }
    images += inbox.images
    if let text = inbox.text { draft = text }
    focused = true
  }

  /// Clears the composer at once, and puts the prompt back if the send fails
  /// (ChatView.tsx restores the draft the same way).
  private func send(alternate: Bool = false) {
    guard canSend, connected else { return }
    let mode = delivery(alternate: alternate)
    submit { text, attached in await onSend(text, attached, mode) }
  }

  private func submit(_ action: @escaping (String, [ImageDraft]) async -> Bool) {
    let (text, attached, cited) = (draft, images, citations)
    draft = ""
    images = []
    citations = []
    rejected = nil
    // The web serializes each chip where it sits; these lead the prompt.
    let prompt = (cited.map(\.serialized) + [text]).filter { !$0.isEmpty }.joined(separator: " ")
    Task {
      guard !(await action(prompt, attached)) else { return }
      let current = draft.trimmingCharacters(in: .whitespacesAndNewlines)
      draft = current.isEmpty ? text : text + "\n\n" + draft
      images = attached + images
      citations = cited + citations
    }
  }

  private var citationStrip: some View {
    ScrollView(.horizontal, showsIndicators: false) {
      HStack(spacing: Zoom.px(6)) {
        ForEach(citations) { citation in
          HStack(spacing: Zoom.px(4)) {
            Image(systemName: "quote.opening").font(.scaled(10))
            Text(citation.label).lineLimit(1)
            Button { citations.removeAll { $0 == citation } } label: {
              Image(systemName: "xmark").font(.scaled(9, weight: .semibold))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove quote")
          }
          .font(Theme.Text.xs)
          .foregroundStyle(Theme.mutedForeground)
          .padding(.horizontal, Zoom.px(8)).padding(.vertical, Zoom.px(4))
          .background(Theme.mutedForeground.opacity(0.12), in: Capsule())
          .help(citation.text)
        }
      }
    }
  }

  /// ChatView.tsx and composer-logic.ts commands. The pickers open by clicking
  /// their pills, as the web clicks its `data-composer-shortcut` buttons.
  private var handlers: [String: () -> Bool] {
    let click = Shortcuts.shared.click
    return [
      "composer.stash": {
        stashDraft()
        return true
      },
      "composer.searchPromptHistory": {
        showingHistory = true
        return true
      },
      "modelPicker.toggle": { click("composer.model") },
      "composer.effort": { click("composer.effort") },
      "composer.mode": { click("composer.mode") },
      // The opposite of the follow-up behavior: steer when Enter queues.
      "composer.sendAlternate": {
        guard running, canSend, connected else { return false }
        send(alternate: true)
        return true
      },
      "composer.sendAndNewThread": {
        guard canSend, connected else { return false }
        send()
        Shortcuts.shared.run("chat.newLocal")
        return true
      },
      "composer.sendBackground": {
        guard canSend, connected, let onSendBackground else { return false }
        submit(onSendBackground)
        return true
      },
    ]
  }
}

/// The footer pills. Equatable on the values only, so typing in the prompt
/// does not rebuild the menus.
private struct ComposerControls: View, @MainActor Equatable {
  let settings: ComposerSettings
  let providers: [ProviderOption]
  let onModelSelection: (JSON) -> Void
  let onRuntimeMode: (String) -> Void
  let onInteractionMode: (String) -> Void
  /// Pills the user hid from the row (right-click to toggle); their settings still apply.
  @AppStorage("composer.hiddenControls") private var hiddenRaw = ""

  private var hidden: Set<String> { Set(hiddenRaw.split(separator: ",").map(String.init)) }

  private func toggle(_ control: String) {
    var next = hidden
    if next.contains(control) { next.remove(control) } else { next.insert(control) }
    hiddenRaw = next.sorted().joined(separator: ",")
  }

  /// runtimeModeConfig.ts
  static let accessModes: [(id: String, label: String, icon: String, detail: String)] = [
    ("approval-required", "Supervised", "lock", "Ask before commands and file changes."),
    ("auto-accept-edits", "Auto-accept edits", "pencil.line", "Auto-approve edits, ask before other actions."),
    ("auto", "Auto", "sparkles", "Supported providers approve routine actions; others still ask."),
    ("full-access", "Full access", "lock.open", "Allow commands and edits without prompts."),
  ]

  static func == (left: Self, right: Self) -> Bool {
    left.settings == right.settings && left.providers == right.providers
  }

  var body: some View {
    let provider = providers.first { $0.id == settings.instanceId }
    let descriptors = settings.descriptors(in: providers)
    let access = Self.accessModes.first { $0.id == settings.runtimeMode } ?? Self.accessModes[0]
    let plan = settings.interactionMode == "plan"
    HStack(spacing: Zoom.px(4)) {
      Menu {
        ForEach(providers) { provider in
          Menu(provider.ready ? provider.name : "\(provider.name) (unavailable)") {
            ForEach(provider.models) { model in
              Button {
                onModelSelection(settings.switching(to: model, of: provider))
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
        visibilitySection
      } label: {
        PillLabel(title: settings.label(in: providers)) { ProviderMarkView(driver: provider?.driver ?? "") }
      }
      .composerPill()
      .shortcutAnchor("composer.model")
      .help("Model")
      if !descriptors.isEmpty, !hidden.contains("options") {
        separator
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
          visibilitySection
        } label: {
          PillLabel(title: traitsLabel(descriptors)) { Image(systemName: "brain") }
        }
        .composerPill()
        .shortcutAnchor("composer.effort")
        .help("Model options")
      }
      if !hidden.contains("access") {
        separator
        Menu {
          Picker("Access", selection: Binding(get: { settings.runtimeMode }, set: { onRuntimeMode($0) })) {
            ForEach(Self.accessModes, id: \.id) { mode in
              Label(mode.label, systemImage: mode.icon).tag(mode.id)
            }
          }
          .pickerStyle(.inline)
          .labelsHidden()
          visibilitySection
        } label: {
          PillLabel(title: access.label) { Image(systemName: access.icon) }
        }
        .composerPill()
        .shortcutAnchor("composer.mode")
        .help(access.detail)
      }
      if !hidden.contains("mode") {
        separator
        Button { onInteractionMode(plan ? "default" : "plan") } label: {
          HStack(spacing: Zoom.px(6)) {
            Image(systemName: plan ? "pencil.and.ruler" : "hammer").font(.scaled(13))
            Text(plan ? "Plan" : "Build")
          }
        }
        .buttonStyle(ComposerPillStyle(active: plan))
        .help(plan ? "Plan mode — click to return to normal build mode" : "Default mode — click to enter plan mode")
      }
    }
    .fixedSize()
    .contextMenu { visibilityToggles }
  }

  /// A pill's menu opens on right-click too, so each one ends with the toggles
  /// the row's context menu offers.
  @ViewBuilder private var visibilitySection: some View {
    Divider()
    Menu("Show in Composer") { visibilityToggles }
  }

  @ViewBuilder private var visibilityToggles: some View {
    Toggle("Model Options", isOn: Binding(get: { !hidden.contains("options") }, set: { _ in toggle("options") }))
    Toggle("Access", isOn: Binding(get: { !hidden.contains("access") }, set: { _ in toggle("access") }))
    Toggle("Build / Plan", isOn: Binding(get: { !hidden.contains("mode") }, set: { _ in toggle("mode") }))
  }

  private var separator: some View {
    Rectangle().fill(Theme.border).frame(width: 1, height: Zoom.px(16)).padding(.horizontal, 2)
  }

  /// modelTraits.ts `buildTraitsTriggerDisplay`: selected labels joined by
  /// " · ", with fast mode folded into the first label.
  private func traitsLabel(_ descriptors: [ProviderOption.OptionDescriptor]) -> String {
    var labels: [String] = []
    var fast: Bool?
    for descriptor in descriptors {
      let value = settings.value(of: descriptor)
      if let choices = descriptor.choices {
        labels.append(choices.first { $0.id == value.string }?.label ?? value.string ?? "")
      } else if descriptor.id == "fastMode" {
        fast = value.bool == true
      } else {
        labels.append("\(descriptor.label) \(value.bool == true ? "On" : "Off")")
      }
    }
    labels.removeAll(where: \.isEmpty)
    if fast == true {
      if labels.isEmpty { labels.append("Fast") } else { labels[0] += " Fast" }
    }
    return labels.isEmpty ? (fast == nil ? "Options" : "Normal") : labels.joined(separator: " · ")
  }
}

extension EnvironmentValues {
  @Entry var compactComposerPills = false
}

private struct PillLabel<Icon: View>: View {
  let title: String
  @ViewBuilder let icon: Icon
  @Environment(\.compactComposerPills) private var compact

  var body: some View {
    HStack(spacing: Zoom.px(6)) {
      icon.font(.scaled(13)).frame(width: Zoom.px(16), height: Zoom.px(16))
      if !compact { Text(title).lineLimit(1) }
      Image(systemName: "chevron.down").font(.scaled(9, weight: .semibold)).foregroundStyle(Theme.mutedForeground)
    }
  }
}

extension View {
  fileprivate func composerPill() -> some View {
    menuStyle(.button).buttonStyle(ComposerPillStyle()).menuIndicator(.hidden).fixedSize()
  }
}

/// ComposerControl.tsx (size sm): 28 pt, muted label, accent fill on hover.
struct ComposerPillStyle: ButtonStyle {
  var active = false

  func makeBody(configuration: Configuration) -> some View {
    PillBody(configuration: configuration, active: active)
  }

  private struct PillBody: View {
    let configuration: Configuration
    let active: Bool
    @State private var hovering = false
    @Environment(\.isEnabled) private var enabled

    var body: some View {
      let lit = hovering || active || configuration.isPressed
      configuration.label
        .font(Theme.Text.sm.weight(.medium))
        .foregroundStyle(lit ? Theme.foreground : Theme.mutedForeground)
        .padding(.horizontal, Zoom.px(10))
        .frame(height: Zoom.px(28))
        .background(lit ? Theme.accent : .clear, in: RoundedRectangle(cornerRadius: Zoom.px(8), style: .continuous))
        .contentShape(Rectangle())
        .opacity(enabled ? 1 : 0.64)
        .onHover { hovering = $0 }
    }
  }
}

/// Ghost `icon-sm` button: 28 pt square, accent fill on hover.
struct ComposerIconStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View { IconBody(configuration: configuration) }

  private struct IconBody: View {
    let configuration: Configuration
    @State private var hovering = false

    var body: some View {
      configuration.label
        .foregroundStyle(hovering ? Theme.foreground : Theme.mutedForeground)
        .frame(width: Zoom.px(28), height: Zoom.px(28))
        .background(hovering || configuration.isPressed ? Theme.accent : .clear, in: RoundedRectangle(cornerRadius: Zoom.px(8)))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
  }
}

/// The round send / stop button.
struct ComposerCircleStyle: ButtonStyle {
  let fill: Color
  @Environment(\.isEnabled) private var enabled

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .foregroundStyle(.white)
      .frame(width: Zoom.px(32), height: Zoom.px(32))
      .background(fill.opacity(configuration.isPressed ? 0.85 : 1), in: Circle())
      .shadow(color: fill.opacity(enabled ? 0.24 : 0), radius: 1, y: 1)
      .opacity(enabled ? 1 : 0.64)
      .contentShape(Circle())
  }
}

struct ProviderMarkView: View {
  let driver: String

  var body: some View {
    switch driver {
    case "claudeAgent":
      if let image = ProviderMark.claude { Image(nsImage: image).resizable().scaledToFit() }
    case "codex":
      if let image = ProviderMark.openAI {
        Image(nsImage: image).renderingMode(.template).resizable().scaledToFit().foregroundStyle(Theme.foreground)
      }
    default:
      Image(systemName: "cpu")
    }
  }
}

/// A picked image (64 pt thumbnail) or file (chip) before sending.
private struct DraftAttachmentView: View {
  let draft: ImageDraft
  let onRemove: () -> Void
  @State private var thumbnail: NSImage?

  var body: some View {
    if draft.isImage {
      ZStack {
        Theme.muted
        if let thumbnail { Image(nsImage: thumbnail).resizable().scaledToFill() }
      }
      .frame(width: Zoom.px(64), height: Zoom.px(64))
      .clipShape(RoundedRectangle(cornerRadius: Zoom.px(8), style: .continuous))
      .overlay { RoundedRectangle(cornerRadius: Zoom.px(8), style: .continuous).strokeBorder(Theme.border) }
      .overlay(alignment: .topTrailing) { removeButton.padding(Zoom.px(4)) }
      .help(draft.name)
      .task(id: draft.id) { thumbnail = Self.thumbnail(draft.data) }
    } else {
      HStack(spacing: Zoom.px(6)) {
        Image(systemName: "doc").foregroundStyle(Theme.mutedForeground)
        Text(draft.name).foregroundStyle(Theme.foreground).lineLimit(1)
        Text(draft.data.count.formatted(.byteCount(style: .file))).font(Theme.Text.xxs).foregroundStyle(Theme.mutedForeground)
        removeButton
      }
      .font(Theme.Text.xs)
      .padding(.leading, Zoom.px(8))
      .padding(.trailing, Zoom.px(4))
      .frame(height: Zoom.px(28))
      .overlay { RoundedRectangle(cornerRadius: Theme.radiusSmall).strokeBorder(Theme.border) }
    }
  }

  private var removeButton: some View {
    Button(action: onRemove) {
      Image(systemName: "xmark").font(.scaled(8, weight: .bold)).foregroundStyle(.white)
        .frame(width: Zoom.px(18), height: Zoom.px(18))
        .background(.black.opacity(0.6), in: Circle())
    }
    .buttonStyle(.plain)
    .help("Remove \(draft.name)")
  }

  /// Decodes a small thumbnail once instead of the full image on every render.
  static func thumbnail(_ data: Data) -> NSImage? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
      let image = CGImageSourceCreateThumbnailAtIndex(
        source, 0,
        [
          kCGImageSourceCreateThumbnailFromImageAlways: true,
          kCGImageSourceCreateThumbnailWithTransform: true,
          kCGImageSourceThumbnailMaxPixelSize: 128,
        ] as CFDictionary)
    else { return nil }
    return NSImage(cgImage: image, size: .zero)
  }
}

struct PendingRequestView: View {
  let request: PendingRequest
  let thread: ThreadModel
  @State private var selections: [String: Set<String>] = [:]
  @State private var custom: [String: String] = [:]

  var body: some View {
    VStack(alignment: .leading, spacing: Zoom.px(10)) {
      switch request.kind {
      case .approval(let kind, let prompt, let options):
        Label(Self.title(kind), systemImage: "shield").font(Theme.Text.sm.weight(.semibold))
          .labelStyle(TintedIconLabel(tint: Theme.warning))
        Text(prompt).font(Theme.Text.mono).textSelection(.enabled).lineLimit(12)
        HStack {
          ForEach(options) { option in
            Button(option.label) { Task { await thread.respond(to: request.id, decision: option.decision) } }
              .buttonStyle(.bordered)
              .tint(option.decision == "decline" || option.decision == "cancel" ? .red : nil)
          }
        }
      case .input(let questions):
        Label("The agent has a question", systemImage: "questionmark.bubble").font(Theme.Text.sm.weight(.semibold))
          .labelStyle(TintedIconLabel(tint: Theme.warning))
        ForEach(questions) { question in
          VStack(alignment: .leading, spacing: Zoom.px(6)) {
            Text(question.header).font(Theme.Text.sm.weight(.semibold))
            Text(question.question)
            ForEach(question.options) { option in
              Toggle(isOn: binding(question, option.value)) {
                VStack(alignment: .leading) {
                  Text(option.label)
                  if !option.description.isEmpty {
                    Text(option.description).font(.ui(.caption)).foregroundStyle(.secondary)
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
    .font(Theme.Text.sm)
    .padding(Zoom.px(12))
    .composerDrawer(tint: Theme.warning)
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
    VStack(alignment: .leading, spacing: Zoom.px(6)) {
      HStack {
        Label("Queued", systemImage: "list.bullet").foregroundStyle(Theme.mutedForeground)
        Text("\(queue.queued.count)").fontWeight(.medium).foregroundStyle(Theme.mutedForeground).monospacedDigit()
        Spacer()
        if queue.isHeld {
          Text("Paused").foregroundStyle(.orange).font(.ui(.caption))
          Button("Resume") { Task { await thread.resumeQueue() } }
        }
      }
      ForEach(Array(queue.queued.enumerated()), id: \.element.id) { index, entry in
        HStack(alignment: .top, spacing: Zoom.px(6)) {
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
            Text(AssistantCitation.plain(entry.text)).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
            if queue.canReorder {
              Button { Task { await thread.moveQueued(entry.runId, before: index > 0 ? queue.queued[index - 1].runId : nil) } } label: {
                Image(systemName: "arrow.up")
              }
              .disabled(index == 0)
              .help("Move up")
              .accessibilityLabel("Move up")
              Button {
                Task { await thread.moveQueued(entry.runId, before: index + 2 < queue.queued.count ? queue.queued[index + 2].runId : nil) }
              } label: {
                Image(systemName: "arrow.down")
              }
              .disabled(index == queue.queued.count - 1)
              .help("Move down")
              .accessibilityLabel("Move down")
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
            .accessibilityLabel("Remove from queue")
          }
        }
        .buttonStyle(.borderless)
        .foregroundStyle(Theme.foreground.opacity(0.8))
      }
    }
    .font(Theme.Text.xs)
    .padding(.horizontal, Zoom.px(12))
    .padding(.vertical, Zoom.px(8))
    .composerDrawer()
    .shortcutHandlers([
      "thread.steerQueuedMessage": {
        guard queue.canPromoteToSteer, let first = queue.queued.first else { return false }
        Task { await thread.promoteQueued(first.runId) }
        return true
      },
      // Only from the start of the prompt, so ⌥↑ still moves the caret otherwise.
      "thread.editQueuedMessage": {
        guard editing == nil, let last = queue.queued.last,
          (NSApp.keyWindow?.firstResponder as? NSTextView)?.selectedRange().location == 0
        else { return false }
        editText = last.text
        editing = last.runId
        return true
      },
    ])
  }
}

/// ComposerBanner.tsx attached surface: a tab inset from the card's sides
/// that sits on the composer's top edge.
extension View {
  func composerDrawer(tint: Color? = nil) -> some View {
    let shape = UnevenRoundedRectangle(topLeadingRadius: Zoom.px(16), topTrailingRadius: Zoom.px(16), style: .continuous)
    return frame(maxWidth: .infinity, alignment: .leading)
      .background {
        shape.fill(Theme.card)
        if let tint { shape.fill(tint.opacity(0.08)) }
      }
      .overlay { shape.strokeBorder(tint.map { $0.opacity(0.28) } ?? Theme.composerOutline) }
      .frame(maxWidth: Theme.chatContentMaxWidth - 44)
      .padding(.horizontal, Zoom.px(16))
      .padding(.top, Zoom.px(8))
      .frame(maxWidth: .infinity)
  }
}

private struct TintedIconLabel: LabelStyle {
  let tint: Color

  func makeBody(configuration: Configuration) -> some View {
    HStack(spacing: Zoom.px(8)) {
      configuration.icon.foregroundStyle(tint)
      configuration.title
    }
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
        Label(attachment.name, systemImage: "doc").font(.ui(.caption)).lineLimit(1).padding(Zoom.px(6))
      }
    }
    .frame(width: attachment.isImage ? 96 : nil, height: attachment.isImage ? 72 : nil)
    .clipShape(RoundedRectangle(cornerRadius: Zoom.px(6)))
    .background(.quaternary.opacity(attachment.isImage ? 0 : 0.6), in: RoundedRectangle(cornerRadius: Zoom.px(6)))
    .help(attachment.name)
    .task {
      guard attachment.isImage, image == nil, let connection else { return }
      image = await AttachmentImages.image(id: attachment.id, name: attachment.name, mimeType: attachment.mimeType, connection: connection)
    }
  }
}

/// Liquid Glass where the system has it, like the sidebar's thread card; the
/// web's card with an outline and shadow before macOS 26.
private struct ComposerSurface: ViewModifier {
  let dark: Bool

  func body(content: Content) -> some View {
    let shape = RoundedRectangle(cornerRadius: Zoom.px(24), style: .continuous)
    if #available(macOS 26, *) {
      content.glassEffect(.regular, in: shape).contentShape(shape)
    } else {
      content
        .background { shape.fill(Theme.card).shadow(color: .black.opacity(dark ? 0 : 0.1), radius: 14, y: 8) }
        .overlay { shape.strokeBorder(Theme.composerOutline) }
    }
  }
}
