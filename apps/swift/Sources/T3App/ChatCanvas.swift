import Foundation
import T3Core

/// What the chat lane depends on besides the canvas width (ChatCanvas.tsx
/// measurements). The web lays out in CSS pixels, so points go in divided by
/// the zoom factor and come out multiplied, keeping every width and zoom on
/// the web's layout.
struct ChatCanvasMetrics: Equatable {
  var detailsOpen: Bool
  var height: CGFloat
  /// The window width, for the `sm:` breakpoint that picks the lane padding.
  var viewportWidth: CGFloat
  /// `--chat-content-max-width` in CSS pixels; `.infinity` for full width.
  var maxContentWidth: CGFloat
  var zoom: CGFloat

  private var padding: Double { ChatCanvasLayout.padding(viewportWidth: viewportWidth / zoom) }

  private func placement(width: CGFloat) -> ChatCanvasLayout.DetailsCardPlacement? {
    ChatCanvasLayout.detailsCard(containerWidth: width / zoom, containerHeight: height / zoom, padding: padding)
  }

  /// The card fits beside the lane; otherwise the web opens it as a popover.
  func detailsCardInline(width: CGFloat) -> Bool { placement(width: width) != nil }

  /// The content lane, in points from the canvas's leading edge.
  func lane(width: CGFloat) -> (x: CGFloat, width: CGFloat) {
    let container = width / zoom
    // The width probe is `box-content`, so "full" measures the canvas itself.
    let maxChatWidth = maxContentWidth.isFinite ? maxContentWidth : container
    let card = detailsOpen ? placement(width: width) : nil
    let chat = ChatCanvasLayout.chat(
      containerWidth: container, padding: padding, maxChatWidth: maxChatWidth,
      detailsCard: card.map { .init(left: $0.x, right: $0.x + $0.width, bottom: $0.y + $0.height) })
    let lane = ChatCanvasLayout.lane(containerWidth: container, chat: chat, padding: padding, maxContentWidth: maxChatWidth)
    return ((lane.x * zoom).rounded(), max(1, (lane.width * zoom).rounded(.down)))
  }
}
