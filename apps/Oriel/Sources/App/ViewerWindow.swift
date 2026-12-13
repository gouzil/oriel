import AVFoundation
import AppKit
import CoreMedia
import SwiftUI

/// Native macOS window that shows the shared Fixed window. It is created when
/// the person picks a window and only ordered on screen after the first picture
/// decodes, so “连接中” is visible in the picker instead of an empty window.
final class ViewerWindow: NSObject, NSWindowDelegate {
  let window: NSWindow
  private let surface = VideoSurfaceView()
  private let decoder = VideoDecoder()
  private let peer: String
  private let windowTitle: String
  private let letter: String
  private let tint: NSColor
  private let statusLabel = NSTextField(labelWithString: "连接中…")
  private var firstFrame = true
  private var decodeSamples: [Double] = []
  private var networkSamples: [Double] = []
  private var displayed = 0
  private var displayedSince = Date()
  private var firstFrameMillis: Double = 0
  private var counters = VideoCounters(
    datagrams: 0, frames: 0, incomplete: 0, missing: 0, duplicates: 0, bytes: 0, malformed: 0,
    sentFrames: 0, sentDatagrams: 0, sendFailures: 0)
  private var timer: Timer?
  private var closed = false
  private var started = Date()

  var onClose: (() -> Void)?
  var onStats: ((VideoMetrics) -> Void)?

  init(peer: String, windowTitle: String, pin: String) {
    self.peer = peer
    self.windowTitle = windowTitle
    self.letter = PickerOrigin(id: pin, name: peer).letter
    self.tint = SourceMark.color(pin)
    let rect = NSRect(x: 0, y: 0, width: 720, height: 500)
    window = NSWindow(
      contentRect: rect,
      styleMask: [.titled, .closable, .miniaturizable, .resizable],
      backing: .buffered, defer: false)
    super.init()
    window.title = "\(peer) · \(windowTitle)"
    window.isReleasedWhenClosed = false
    window.delegate = self
    window.titlebarAppearsTransparent = false
    window.contentMinSize = NSSize(width: 360, height: 260)
    window.contentView = makeContent()
    decoder.onFrame = { [weak self] image, pts, frame in
      self?.present(image, pts: pts, frame: frame)
    }
  }

  func show() {
    window.center()
    window.makeKeyAndOrderFront(nil)
    NSApplication.shared.activate(ignoringOtherApps: true)
  }

  func receive(_ frame: ReceivedFrame) {
    decoder.decode(frame)
  }

  func close() {
    guard !closed else { return }
    closed = true
    timer?.invalidate()
    timer = nil
    decoder.invalidate()
    surface.clear()
    window.orderOut(nil)
    onClose?()
  }

  func windowWillClose(_ notification: Notification) {
    guard !closed else { return }
    closed = true
    timer?.invalidate()
    timer = nil
    decoder.invalidate()
    onClose?()
  }

  // MARK: - Presentation

  private func present(_ image: CVImageBuffer, pts: CMTime, frame: ReceivedFrame) {
    let decoded = Date()
    guard let sample = sampleBuffer(image, pts: pts) else { return }
    DispatchQueue.main.async { [weak self] in
      guard let self, !self.closed else { return }
      self.surface.enqueue(sample)
      self.displayed += 1
      self.networkSamples.append(Double(frame.assembledMicros - frame.sentMicros) / 1000)
      self.decodeSamples.append(decoded.timeIntervalSince1970 * 1000 - Double(frame.assembledMicros) / 1000)
      if self.networkSamples.count > 240 { self.networkSamples.removeFirst() }
      if self.decodeSamples.count > 240 { self.decodeSamples.removeFirst() }
      if self.firstFrame {
        self.firstFrame = false
        self.firstFrameMillis = Date().timeIntervalSince1970 * 1000 - Double(frame.sentMicros) / 1000
        self.sizeToVideo(width: CVPixelBufferGetWidth(image), height: CVPixelBufferGetHeight(image))
        self.window.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
        self.startTimer()
      }
    }
  }

  private func sampleBuffer(_ image: CVImageBuffer, pts: CMTime) -> CMSampleBuffer? {
    var format: CMVideoFormatDescription?
    guard
      CMVideoFormatDescriptionCreateForImageBuffer(
        allocator: kCFAllocatorDefault, imageBuffer: image, formatDescriptionOut: &format) == noErr,
      let format
    else { return nil }
    var timing = CMSampleTimingInfo(
      duration: .invalid, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
    var sample: CMSampleBuffer?
    guard
      CMSampleBufferCreateReadyWithImageBuffer(
        allocator: kCFAllocatorDefault, imageBuffer: image, formatDescription: format,
        sampleTiming: &timing, sampleBufferOut: &sample) == noErr, let sample
    else { return nil }
    CMSetAttachment(
      sample, key: kCMSampleAttachmentKey_DisplayImmediately as CFString,
      value: kCFBooleanTrue, attachmentMode: kCMAttachmentMode_ShouldPropagate)
    return sample
  }

  private func sizeToVideo(width: Int, height: Int) {
    let scale = window.screen?.backingScaleFactor ?? 2
    let visible = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? .zero
    let header: CGFloat = 44
    var content = NSSize(width: CGFloat(width) / scale, height: CGFloat(height) / scale + header)
    let limit = NSSize(
      width: max(360, visible.width * 0.86), height: max(280, visible.height * 0.86))
    let ratio = min(1, min(limit.width / content.width, limit.height / content.height))
    content.width *= ratio
    content.height *= ratio
    window.setContentSize(content)
    if let screen = window.screen ?? NSScreen.main {
      var origin = window.frame.origin
      origin.x = screen.visibleFrame.midX - window.frame.width / 2
      origin.y = screen.visibleFrame.midY - window.frame.height / 2
      window.setFrameOrigin(origin)
    }
  }

  private func startTimer() {
    timer?.invalidate()
    displayedSince = Date()
    displayed = 0
    timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
      self?.publish()
    }
  }

  private func publish() {
    let elapsed = max(0.001, Date().timeIntervalSince(displayedSince))
    displayedSince = Date()
    var metrics = VideoMetrics()
    metrics.frames = UInt64(displayed) + counters.frames
    metrics.datagrams = counters.datagrams
    metrics.incomplete = counters.incomplete
    metrics.missing = counters.missing
    metrics.fps = Double(displayed) / elapsed
    metrics.networkMillis = VideoStatistics.percentile(networkSamples, 0.5)
    metrics.decodeMillis = VideoStatistics.percentile(decodeSamples, 0.5)
    metrics.firstFrameMillis = firstFrameMillis
    metrics.bitrate = 0
    displayed = 0
    onStats?(metrics)
    statusLabel.stringValue = String(
      format: "%.0f fps · 网络 %.0f ms · 解码 %.0f ms",
      metrics.fps, metrics.networkMillis, metrics.decodeMillis)
  }

  // MARK: - Content

  private func makeContent() -> NSView {
    let content = NSView()
    let header = NSView()
    header.wantsLayer = true
    header.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor

    let badge = NSTextField(labelWithString: letter)
    badge.font = .systemFont(ofSize: 14, weight: .bold)
    badge.alignment = .center
    badge.wantsLayer = true
    badge.layer?.cornerRadius = 14
    badge.layer?.borderWidth = 1.5
    badge.layer?.borderColor = tint.cgColor
    badge.layer?.backgroundColor = tint.withAlphaComponent(0.16).cgColor

    let name = NSTextField(labelWithString: "\(peer) · \(windowTitle)")
    name.font = .systemFont(ofSize: 13, weight: .semibold)
    name.lineBreakMode = .byTruncatingTail
    let source = NSTextField(labelWithString: "来源 \(peer) · 只读")
    source.font = .systemFont(ofSize: 11)
    source.textColor = .secondaryLabelColor
    statusLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    statusLabel.textColor = .secondaryLabelColor

    let labels = NSStackView(views: [name, source])
    labels.orientation = .vertical
    labels.alignment = .leading
    labels.spacing = 1

    for view in [header, badge, labels, statusLabel] as [NSView] {
      view.translatesAutoresizingMaskIntoConstraints = false
    }
    content.addSubview(header)
    header.addSubview(badge)
    header.addSubview(labels)
    header.addSubview(statusLabel)
    surface.translatesAutoresizingMaskIntoConstraints = false
    content.addSubview(surface)

    NSLayoutConstraint.activate([
      header.topAnchor.constraint(equalTo: content.topAnchor),
      header.leadingAnchor.constraint(equalTo: content.leadingAnchor),
      header.trailingAnchor.constraint(equalTo: content.trailingAnchor),
      header.heightAnchor.constraint(equalToConstant: 44),
      badge.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 14),
      badge.centerYAnchor.constraint(equalTo: header.centerYAnchor),
      badge.widthAnchor.constraint(equalToConstant: 28),
      badge.heightAnchor.constraint(equalToConstant: 28),
      labels.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 10),
      labels.centerYAnchor.constraint(equalTo: header.centerYAnchor),
      labels.trailingAnchor.constraint(lessThanOrEqualTo: statusLabel.leadingAnchor, constant: -12),
      statusLabel.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -14),
      statusLabel.centerYAnchor.constraint(equalTo: header.centerYAnchor),
      surface.topAnchor.constraint(equalTo: header.bottomAnchor),
      surface.leadingAnchor.constraint(equalTo: content.leadingAnchor),
      surface.trailingAnchor.constraint(equalTo: content.trailingAnchor),
      surface.bottomAnchor.constraint(equalTo: content.bottomAnchor),
    ])
    return content
  }
}

/// AVSampleBufferDisplayLayer decodes nothing itself here: frames arrive already
/// decoded, so the layer only presents them at the right size and scale.
final class VideoSurfaceView: NSView {
  private let display = AVSampleBufferDisplayLayer()

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    let root = CALayer()
    root.backgroundColor = NSColor.black.cgColor
    layer = root
    display.videoGravity = .resizeAspect
    display.backgroundColor = NSColor.black.cgColor
    root.addSublayer(display)
    display.frame = bounds
    display.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
  }

  required init?(coder: NSCoder) { nil }

  override func layout() {
    super.layout()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    display.frame = bounds
    CATransaction.commit()
  }

  func enqueue(_ sample: CMSampleBuffer) {
    if display.status == .failed {
      display.flush()
    }
    display.enqueue(sample)
  }

  func clear() {
    display.flushAndRemoveImage()
  }
}

enum SourceMark {
  static let palette: [NSColor] = [
    .systemTeal, .systemIndigo, .systemOrange, .systemPink, .systemBlue, .systemPurple
  ]

  static func color(_ pin: String) -> NSColor {
    let byte = UInt8(pin.prefix(2), radix: 16) ?? 0
    return palette[Int(byte) % palette.count]
  }
}
