import Foundation

/// Port of apps/web/src/components/chat/chatCanvasLayout.ts
/// `resolveChatCanvasLayout` (without the preview mini-player, which this app
/// does not have) and threadDetailsCardLayout.ts
/// `resolveThreadDetailsCardLayout`, plus the index.css rules that turn the
/// result into the timeline and composer lanes. All lengths are CSS pixels;
/// callers scale by the zoom factor.
public enum ChatCanvasLayout {
  public static let detailsCardClearance = 32.0
  public static let detailsCardGap = 12.0
  public static let detailsCardWidth = 280.0
  /// `ps-3 sm:ps-12` on the width probe and `.chat-composer-lane`.
  public static func padding(viewportWidth: Double) -> Double { viewportWidth >= 640 ? 48 : 12 }
  /// `min-w-[40rem]` on the width probe.
  public static let minChatWidth = 640.0

  public struct Obstacle: Equatable, Sendable {
    public let left, right, bottom: Double
    public init(left: Double, right: Double, bottom: Double) { (self.left, self.right, self.bottom) = (left, right, bottom) }
  }

  public struct Chat: Equatable, Sendable {
    public let left, width, insetStart, insetEnd: Double
  }

  public struct DetailsCardPlacement: Equatable, Sendable {
    public let x, width, y, height: Double
  }

  /// `resolveChatCanvasLayout(...).chat` with `preview: null`.
  public static func chat(
    containerWidth: Double, padding: Double = 48, maxChatWidth: Double = 768, detailsCard: Obstacle? = nil
  ) -> Chat {
    let centeredWidth = max(0, min(maxChatWidth, containerWidth - padding * 2))
    let laneRight = detailsCard.map { $0.left - detailsCardClearance } ?? containerWidth - padding
    let normalWidth = max(0, min(centeredWidth, laneRight - padding))
    let normalLeft = max(padding, min((containerWidth - normalWidth) / 2, laneRight - normalWidth))
    return Chat(
      left: normalLeft, width: normalWidth, insetStart: 0,
      insetEnd: max(0, containerWidth - normalLeft * 2 - normalWidth))
  }

  /// `resolveThreadDetailsCardLayout` with no preview frame: where the inline
  /// card goes, or nil when the canvas is too small and the card is a popover.
  public static func detailsCard(
    containerWidth: Double, containerHeight: Double, padding: Double, minChatWidth: Double = minChatWidth,
    topInset: Double = 0
  ) -> DetailsCardPlacement? {
    let x = containerWidth - detailsCardWidth - detailsCardGap
    if x - detailsCardClearance - padding < minChatWidth { return nil }
    let y = detailsCardGap + topInset
    let height = containerHeight - y - detailsCardGap
    if height < 160 { return nil }
    return DetailsCardPlacement(x: x, width: detailsCardWidth, y: y, height: height)
  }

  /// Where the content lane (`.chat-content-lane`, at most `maxContentWidth`
  /// and centered) sits: inside the timeline's and composer's inline padding,
  /// which is `padding` plus the chat's insets.
  public static func lane(
    containerWidth: Double, chat: Chat, padding: Double, maxContentWidth: Double
  ) -> (x: Double, width: Double) {
    let start = padding + chat.insetStart
    let available = max(0, containerWidth - start - padding - chat.insetEnd)
    let width = min(maxContentWidth, available)
    return (start + (available - width) / 2, width)
  }
}
