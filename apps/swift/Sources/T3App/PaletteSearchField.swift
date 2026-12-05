import AppKit
import SwiftUI

/// The palette's borderless search field. It takes focus when shown and
/// reports the keys the palette navigates with instead of editing text.
struct PaletteSearchField: NSViewRepresentable {
  enum Key { case up, down, enter, escape, backspaceWhenEmpty }

  @Binding var text: String
  let placeholder: String
  /// Returns true when the palette used the key.
  let onKey: (Key) -> Bool

  func makeNSView(context: Context) -> NSTextField {
    let field = NSTextField()
    field.isBordered = false
    field.drawsBackground = false
    field.focusRingType = .none
    field.font = .systemFont(ofSize: Zoom.px(15))
    field.cell?.isScrollable = true
    field.cell?.wraps = false
    field.delegate = context.coordinator
    DispatchQueue.main.async { field.window?.makeFirstResponder(field) }
    return field
  }

  func updateNSView(_ field: NSTextField, context: Context) {
    context.coordinator.parent = self
    if field.stringValue != text { field.stringValue = text }
    if field.placeholderString != placeholder { field.placeholderString = placeholder }
  }

  func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

  @MainActor final class Coordinator: NSObject, NSTextFieldDelegate {
    var parent: PaletteSearchField

    init(parent: PaletteSearchField) { self.parent = parent }

    func controlTextDidChange(_ note: Notification) {
      guard let field = note.object as? NSTextField else { return }
      let changed = CACurrentMediaTime()
      parent.text = field.stringValue
      // Edit-to-updated-list time, for measuring the palette over the blur.
      if Debug.tracing {
        let text = field.stringValue
        DispatchQueue.main.async {
          Debug.trace("palette keystroke '\(text)' \(String(format: "%.1f", (CACurrentMediaTime() - changed) * 1000)) ms")
        }
      }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
      return switch selector {
      case #selector(NSResponder.moveUp(_:)): parent.onKey(.up)
      case #selector(NSResponder.moveDown(_:)): parent.onKey(.down)
      case #selector(NSResponder.insertNewline(_:)): parent.onKey(.enter)
      case #selector(NSResponder.cancelOperation(_:)): parent.onKey(.escape)
      case #selector(NSResponder.deleteBackward(_:)) where textView.string.isEmpty: parent.onKey(.backspaceWhenEmpty)
      default: false
      }
    }
  }
}
