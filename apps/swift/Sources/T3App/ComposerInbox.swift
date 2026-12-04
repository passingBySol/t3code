import Foundation

/// Text and attachments waiting for the next composer on screen: window
/// captures and `t3code://` prompt links. A composer that is already mounted
/// takes them on `.composerInbox`; one that mounts later takes them on appear.
@MainActor
enum ComposerInbox {
  private static var images: [ImageDraft] = []
  private static var text: String?

  static func deliver(images more: [ImageDraft] = [], text: String? = nil) {
    images += more
    if let text { self.text = text }
    NotificationCenter.default.post(name: .composerInbox, object: nil)
  }

  static func take() -> (images: [ImageDraft], text: String?)? {
    guard !images.isEmpty || text != nil else { return nil }
    defer {
      images = []
      text = nil
    }
    return (images, text)
  }
}

extension Notification.Name {
  static let composerInbox = Notification.Name("T3ComposerInbox")
}
