import AVFoundation
import SwiftUI
import T3Core
import WebKit

/// Screenshots and recordings of hosted tabs, kept like the desktop's
/// `browser-artifacts` and offered for Reveal / Copy path rather than attached.
enum Artifacts {
  static var directory: URL {
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    return base.appendingPathComponent("T3 Code/browser-artifacts", isDirectory: true)
  }

  static func url(kind: String, ext: String) throws -> URL {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let stamp = String(Int(Date().timeIntervalSince1970 * 1000), radix: 36)
    return directory.appendingPathComponent("browser-\(kind)-\(stamp).\(ext)")
  }

  static func save(_ data: Data, kind: String, ext: String) throws -> URL {
    let url = try url(kind: kind, ext: ext)
    try data.write(to: url)
    return url
  }
}

extension NSImage {
  var png: Data? {
    guard let tiff = tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { return nil }
    return rep.representation(using: .png, properties: [:])
  }

  var cgImage: CGImage? { cgImage(forProposedRect: nil, context: nil, hints: nil) }
}

/// Records a hosted tab to H.264 by snapshotting the page at 30 fps
/// (`DEFAULT_BROWSER_RECORDING_FRAME_RATE`). The timer only runs while recording,
/// and a frame is skipped while the previous one is still being written.
@MainActor
final class PageRecorder {
  private let webView: WKWebView
  private let frames: FrameWriter
  private let started = Date()
  private var timer: Timer?
  private var pending = false

  static let frameRate = 30.0

  init(webView: WKWebView) throws {
    self.webView = webView
    let url = try Artifacts.url(kind: "recording", ext: "mp4")
    let scale = webView.window?.backingScaleFactor ?? 2
    // H.264 wants even dimensions.
    func even(_ value: CGFloat) -> CGFloat { CGFloat(Int(min(value * scale, 3840)) & ~1) }
    let size = CGSize(width: max(2, even(webView.bounds.width)), height: max(2, even(webView.bounds.height)))
    frames = try FrameWriter(url: url, size: size)
    timer = Timer.scheduledTimer(withTimeInterval: 1 / Self.frameRate, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.capture() }
    }
  }

  /// Only the snapshot needs the main actor; drawing and encoding run in `FrameWriter`.
  private func capture() {
    guard !pending else { return }
    pending = true
    let time = CMTime(seconds: Date().timeIntervalSince(started), preferredTimescale: 600)
    Task { [weak self] in
      guard let self else { return }
      defer { self.pending = false }
      guard let image = try? await self.webView.takeSnapshot(configuration: nil).cgImage, self.timer != nil else { return }
      await self.frames.append(image, at: time)
    }
  }

  /// The finished file, or nil if writing failed or it was already stopped.
  func stop() async -> URL? {
    guard let timer else { return nil }
    timer.invalidate()
    self.timer = nil
    return await frames.finish()
  }
}

/// The asset writer side of `PageRecorder`, off the main actor.
private actor FrameWriter {
  private let url: URL
  private let size: CGSize
  private let writer: AVAssetWriter
  private let input: AVAssetWriterInput
  private let adaptor: AVAssetWriterInputPixelBufferAdaptor
  private var finished = false

  init(url: URL, size: CGSize) throws {
    self.url = url
    self.size = size
    writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
    input = AVAssetWriterInput(mediaType: .video, outputSettings: [
      AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: size.width, AVVideoHeightKey: size.height,
    ])
    input.expectsMediaDataInRealTime = true
    adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
      kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
      kCVPixelBufferWidthKey as String: size.width, kCVPixelBufferHeightKey as String: size.height,
    ])
    writer.add(input)
    guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    writer.startSession(atSourceTime: .zero)
  }

  func append(_ image: CGImage, at time: CMTime) {
    guard !finished, input.isReadyForMoreMediaData, let pool = adaptor.pixelBufferPool else { return }
    var buffer: CVPixelBuffer?
    CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
    guard let buffer else { return }
    CVPixelBufferLockBaseAddress(buffer, [])
    let context = CGContext(
      data: CVPixelBufferGetBaseAddress(buffer), width: Int(size.width), height: Int(size.height),
      bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    context?.draw(image, in: CGRect(origin: .zero, size: size))
    CVPixelBufferUnlockBaseAddress(buffer, [])
    adaptor.append(buffer, withPresentationTime: time)
  }

  func finish() async -> URL? {
    guard !finished else { return nil }
    finished = true
    input.markAsFinished()
    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in writer.finishWriting { done.resume() } }
    return writer.status == .completed ? url : nil
  }
}

/// Element picking for hosted tabs: an injected overlay highlights the element
/// under the pointer; a click sends its details, a crop of the page goes with
/// them into the composer (the desktop's `PickedElementPayload`, without the
/// React source lookup).
enum ElementPicker {
  static let handler = "t3pick"

  static let cancelScript = "window.__t3PickCancel && window.__t3PickCancel()"

  static let script = #"""
  (() => {
    if (window.__t3PickCancel) window.__t3PickCancel();
    const box = document.createElement("div");
    box.style.cssText = "position:fixed;z-index:2147483647;pointer-events:none;border:2px solid #3f66e6;background:rgba(63,102,230,.12);border-radius:3px;display:none";
    document.documentElement.appendChild(box);
    let target = null;
    const selector = (el) => {
      if (el.id) return "#" + CSS.escape(el.id);
      const parts = [];
      for (let node = el; node && node.nodeType === 1 && parts.length < 5; node = node.parentElement) {
        if (node.id) { parts.unshift("#" + CSS.escape(node.id)); break; }
        let part = node.tagName.toLowerCase();
        const siblings = node.parentElement ? [...node.parentElement.children].filter((s) => s.tagName === node.tagName) : [];
        if (siblings.length > 1) part += ":nth-of-type(" + (siblings.indexOf(node) + 1) + ")";
        parts.unshift(part);
      }
      return parts.join(" > ");
    };
    const move = (event) => {
      target = event.target;
      const r = target.getBoundingClientRect();
      Object.assign(box.style, { display: "block", left: r.left + "px", top: r.top + "px", width: r.width + "px", height: r.height + "px" });
    };
    const done = (payload) => {
      removeEventListener("mousemove", move, true);
      removeEventListener("click", click, true);
      removeEventListener("keydown", key, true);
      box.remove();
      delete window.__t3PickCancel;
      webkit.messageHandlers.t3pick.postMessage(payload);
    };
    const click = (event) => {
      event.preventDefault();
      event.stopPropagation();
      const el = event.target;
      const r = el.getBoundingClientRect();
      const css = getComputedStyle(el);
      const styles = ["display", "position", "color", "background-color", "font-family", "font-size", "font-weight", "padding", "margin", "border-radius"]
        .map((name) => name + ": " + css.getPropertyValue(name)).join("\n");
      box.remove();
      done({
        pageUrl: location.href, pageTitle: document.title, tagName: el.tagName.toLowerCase(), selector: selector(el),
        htmlPreview: el.outerHTML.slice(0, 500), styles,
        rect: { x: r.left, y: r.top, width: r.width, height: r.height },
      });
    };
    const key = (event) => { if (event.key === "Escape") { event.preventDefault(); done({ cancelled: true }); } };
    window.__t3PickCancel = () => done({ cancelled: true });
    addEventListener("mousemove", move, true);
    addEventListener("click", click, true);
    addEventListener("keydown", key, true);
  })();
  """#

  /// `formatElementDetails` (packages/shared/src/composerContextReferences.ts).
  static func details(_ element: JSON) -> String {
    var lines = ["url: \(element["pageUrl"]?.string ?? "")", "tag: \(element["tagName"]?.string ?? "")"]
    if let title = element["pageTitle"]?.string, !title.isEmpty { lines.append("title: \(title)") }
    if let selector = element["selector"]?.string, !selector.isEmpty { lines.append("selector: \(selector)") }
    func indent(_ text: String) -> String { text.split(separator: "\n", omittingEmptySubsequences: false).map { "  " + $0 }.joined(separator: "\n") }
    if let html = element["htmlPreview"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !html.isEmpty {
      lines.append(contentsOf: ["html:", indent(html)])
    }
    if let styles = element["styles"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !styles.isEmpty {
      lines.append(contentsOf: ["styles:", indent(styles)])
    }
    return lines.joined(separator: "\n")
  }

  @MainActor static func deliver(_ element: JSON, from browser: LocalBrowser, model: PreviewModel) async {
    var image: ImageDraft?
    let rect = element["rect"]
    if let x = rect?["x"]?.number, let y = rect?["y"]?.number, let width = rect?["width"]?.number,
      let height = rect?["height"]?.number, width >= 1, height >= 1
    {
      let configuration = WKSnapshotConfiguration()
      let zoom = browser.zoom
      configuration.rect = CGRect(x: x * zoom, y: y * zoom, width: width * zoom, height: height * zoom)
        .intersection(browser.webView.bounds)
      if !configuration.rect.isEmpty, let snapshot = try? await browser.webView.takeSnapshot(configuration: configuration),
        let png = snapshot.png
      {
        image = ImageDraft(name: "Picked element.png", mimeType: "image/png", data: png)
      }
    }
    let text = "Selected element:\n```\n\(details(element))\n```\n"
    NotificationCenter.default.post(
      name: .composerInsert, object: nil, userInfo: ["threadId": model.threadId, "text": text, "images": image.map { [$0] } ?? []])
  }
}

extension Notification.Name {
  /// `userInfo`: `threadId`, `text` (appended to the draft), `images` ([ImageDraft]).
  static let composerInsert = Notification.Name("T3ComposerInsert")
}
