import AppKit
import ApplicationServices
import T3Core

/// Window capture (apps/desktop/src/snapShot): a global modifier-pair shortcut
/// captures the frontmost window and attaches it to the composer on screen,
/// with the window's accessible text for the agent.
enum SnapShotSettings {
  static let modifiers = ["shift", "control", "alt", "meta"]

  static var enabled: Bool {
    get { UserDefaults.standard.bool(forKey: "snapShot.enabled") }
    set { UserDefaults.standard.set(newValue, forKey: "snapShot.enabled") }
  }

  /// Which modifier to press on both sides of the keyboard at once.
  static var modifier: String {
    get { UserDefaults.standard.string(forKey: "snapShot.modifier") ?? "shift" }
    set { UserDefaults.standard.set(newValue, forKey: "snapShot.modifier") }
  }

  static var includeAccessibility: Bool {
    get { UserDefaults.standard.object(forKey: "snapShot.accessibility") as? Bool ?? true }
    set { UserDefaults.standard.set(newValue, forKey: "snapShot.accessibility") }
  }

  static var playSound: Bool {
    get { UserDefaults.standard.object(forKey: "snapShot.sound") as? Bool ?? true }
    set { UserDefaults.standard.set(newValue, forKey: "snapShot.sound") }
  }

  static func label(_ modifier: String) -> String {
    let name = ["shift": "Shift", "control": "Control", "alt": "Option", "meta": "Command"][modifier] ?? modifier
    return "\(name) + \(name)"
  }
}

@MainActor
final class SnapShotService {
  static let shared = SnapShotService()

  /// Left and right device bits of each modifier (IOLLEvent.h NX_DEVICE*KEYMASK).
  private static let deviceMasks: [String: UInt] = [
    "shift": 0x2 | 0x4, "control": 0x1 | 0x2000, "alt": 0x20 | 0x40, "meta": 0x8 | 0x10,
  ]
  nonisolated private static let maxSize = CGSize(width: 2_560, height: 1_600)
  nonisolated private static let maxAccessibleText = 32_000

  private var monitors: [Any] = []
  private var pairDown = false
  private var capturing = false
  /// Opens or creates the composer a capture lands in.
  var prepareTarget: () -> Void = {}
  private(set) var lastError: String?

  static var screenRecordingGranted: Bool { CGPreflightScreenCaptureAccess() }
  static var accessibilityGranted: Bool { AXIsProcessTrusted() }

  /// Global key monitors need Accessibility; without it the shortcut only
  /// works while T3 Code is in front.
  func configure() {
    monitors.forEach(NSEvent.removeMonitor)
    monitors = []
    pairDown = false
    guard SnapShotSettings.enabled else { return }
    if let global = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged, handler: { [weak self] event in
      MainActor.assumeIsolated { self?.flagsChanged(event) }
    }) {
      monitors.append(global)
    }
    if let local = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged, handler: { [weak self] event in
      self?.flagsChanged(event)
      return event
    }) {
      monitors.append(local)
    }
  }

  static func requestPermissions() {
    if !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }
    if !AXIsProcessTrusted() {
      AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }
  }

  private func flagsChanged(_ event: NSEvent) {
    guard let mask = Self.deviceMasks[SnapShotSettings.modifier] else { return }
    let down = event.modifierFlags.rawValue & mask == mask
    defer { pairDown = down }
    if down, !pairDown { capture() }
  }

  func capture() {
    guard !capturing else { return }
    capturing = true
    let window = Self.frontmostWindow()
    let includeText = SnapShotSettings.includeAccessibility && AXIsProcessTrusted()
    Task {
      defer { capturing = false }
      guard let window else { return fail("No window to capture.") }
      guard let png = await Self.screencapture(windowId: window.id) else {
        return fail(Self.screenRecordingGranted ? "macOS could not capture the window." : "Allow Screen Recording for T3 Code to capture windows.")
      }
      guard let image = await Task.detached(operation: { Self.fit(png) }).value else { return fail("The captured window is too large to attach.") }
      if SnapShotSettings.playSound { NSSound(named: "Pop")?.play() }
      let pid = window.pid
      let text = includeText ? await Task.detached(operation: { Self.accessibleText(pid: pid) }).value : nil
      var source: [String: JSON] = [
        "kind": "snap-shot",
        "capturedAt": .string(Date().formatted(.iso8601.year().month().day().time(includingFractionalSeconds: true))),
        "appName": .string(String((window.appName.isEmpty ? "Window" : window.appName).prefix(255))),
        "windowTitle": .string(String(window.title.prefix(1_000))),
      ]
      if let bundleId = window.bundleId { source["appIdentifier"] = .string(String(bundleId.prefix(255))) }
      if let text, !text.isEmpty { source["accessibleText"] = .string(text) }
      let stamp = Date().formatted(.iso8601).replacingOccurrences(of: ":", with: "-")
      var draft = ImageDraft(name: "window-\(stamp).\(image.ext)", mimeType: image.mimeType, data: image.data)
      draft.source = .object(source)
      lastError = nil
      NSApplication.shared.activate()
      NSApplication.shared.windows.first { $0.canBecomeMain }?.makeKeyAndOrderFront(nil)
      prepareTarget()
      ComposerInbox.deliver(images: [draft])
    }
  }

  private func fail(_ message: String) {
    lastError = message
    Debug.trace("snapShot: \(message)")
    NSSound.beep()
  }

  private struct Window {
    let id: CGWindowID
    let pid: pid_t
    let title: String
    let appName: String
    let bundleId: String?
  }

  /// The frontmost app's topmost normal window; titles need Screen Recording.
  private static func frontmostWindow() -> Window? {
    guard let app = NSWorkspace.shared.frontmostApplication,
      let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        as? [[String: Any]]
    else { return nil }
    let pid = app.processIdentifier
    guard
      let info = list.first(where: {
        ($0[kCGWindowOwnerPID as String] as? pid_t) == pid && ($0[kCGWindowLayer as String] as? Int) == 0
      }),
      let id = info[kCGWindowNumber as String] as? CGWindowID
    else { return nil }
    return Window(
      id: id, pid: pid, title: (info[kCGWindowName as String] as? String ?? "").trimmingCharacters(in: .whitespaces),
      appName: app.localizedName ?? info[kCGWindowOwnerName as String] as? String ?? "", bundleId: app.bundleIdentifier)
  }

  /// `screencapture -l` like MacSnapShot.ts; CGWindowListCreateImage is gone in macOS 15.
  private static func screencapture(windowId: CGWindowID) async -> Data? {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("t3-snapshot-\(UUID().uuidString).png")
    defer { try? FileManager.default.removeItem(at: path) }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    process.arguments = ["-l", String(windowId), "-o", "-x", "-t", "png", path.path]
    let exited: Bool = await withCheckedContinuation { done in
      process.terminationHandler = { done.resume(returning: $0.terminationStatus == 0) }
      do { try process.run() } catch { done.resume(returning: false) }
    }
    guard exited, let data = try? Data(contentsOf: path), data.starts(with: [0x89, 0x50, 0x4E, 0x47]) else { return nil }
    return data
  }

  /// Scales into 2560×1600 and under the 10 MB image limit, JPEG as a last resort.
  nonisolated private static func fit(_ png: Data) -> (data: Data, mimeType: String, ext: String)? {
    guard let rep = NSBitmapImageRep(data: png) else { return nil }
    let size = CGSize(width: rep.pixelsWide, height: rep.pixelsHigh)
    let scale = min(maxSize.width / size.width, maxSize.height / size.height, 1)
    var bitmap = rep
    if scale < 1, let scaled = resize(rep, to: CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())) {
      bitmap = scaled
    }
    if scale >= 1, png.count <= ImageDraft.maxImageBytes { return (png, "image/png", "png") }
    if let data = bitmap.representation(using: .png, properties: [:]), data.count <= ImageDraft.maxImageBytes {
      return (data, "image/png", "png")
    }
    if let data = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.85]),
      data.count <= ImageDraft.maxImageBytes
    {
      return (data, "image/jpeg", "jpg")
    }
    return nil
  }

  nonisolated private static func resize(_ rep: NSBitmapImageRep, to size: CGSize) -> NSBitmapImageRep? {
    guard let cgImage = rep.cgImage,
      let context = CGContext(
        data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return nil }
    context.interpolationQuality = .high
    context.draw(cgImage, in: CGRect(origin: .zero, size: size))
    return context.makeImage().map(NSBitmapImageRep.init(cgImage:))
  }

  /// Visible text of the app's focused window, depth-first, within a time budget.
  nonisolated private static func accessibleText(pid: pid_t) -> String? {
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 0.5)
    var focused: CFTypeRef?
    guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &focused) == .success,
      let window = focused, CFGetTypeID(window) == AXUIElementGetTypeID()
    else { return nil }
    let deadline = Date().addingTimeInterval(1.5)
    var lines: [String] = []
    var length = 0
    var stack = [window as! AXUIElement]
    var visited = 0
    while let element = stack.popLast(), Date() < deadline, length < maxAccessibleText, visited < 20_000 {
      visited += 1
      for attribute in [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
          let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
          lines.last != text
        else { continue }
        lines.append(text)
        length += text.count + 1
        break
      }
      var children: CFTypeRef?
      if AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &children) == .success,
        let list = children as? [AXUIElement]
      {
        stack.append(contentsOf: list.reversed())
      }
    }
    let text = lines.joined(separator: "\n")
    return text.isEmpty ? nil : String(text.prefix(maxAccessibleText))
  }
}
