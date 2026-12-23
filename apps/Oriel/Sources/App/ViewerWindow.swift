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
  private let sourceLabel = NSTextField(labelWithString: "")
  private let reconnectPanel = NSVisualEffectView()
  private let reconnectStack = NSStackView()
  private var measurements: ViewerVideoMeasurements
  private var timer: Timer?
  private var closed = false
  private var controlAuthorized = false
  private var controlResult: WindowControlResult?
  private var reconnecting = false
  private var appObservers: [NSObjectProtocol] = []

  var canPresent: (@MainActor () -> Bool)?
  var onFirstPicture: (() -> Void)?
  var onClose: (() -> Void)?
  var onStats: ((VideoMetrics) -> Void)?
  var onGesture: ((WindowControlAction, CGPoint, CGPoint?) -> Void)?
  var onResize: ((CGSize) -> Void)?
  var onFocus: ((Bool) -> Void)?
  var onRetryReconnect: (() -> Void)?
  var onEndReconnect: (() -> Void)?

  var isFocused: Bool { window.isKeyWindow && NSApplication.shared.isActive }

  init(peer: String, windowTitle: String, pin: String, selectedAt: UInt64) {
    measurements = ViewerVideoMeasurements(selectedAt: selectedAt)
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
    sourceLabel.stringValue = "来源 \(peer) · 只读"
    window.isReleasedWhenClosed = false
    window.delegate = self
    window.titlebarAppearsTransparent = false
    window.contentMinSize = NSSize(width: 360, height: 260)
    window.contentView = makeContent()
    surface.onGesture = { [weak self] action, start, end in
      guard let self, self.isFocused, self.controlAuthorized else { return }
      self.onGesture?(action, start, end)
    }
    decoder.onFrame = { [weak self] image, pts, _, epoch in
      self?.present(image, pts: pts, epoch: epoch)
    }
  }

  func show() {
    window.center()
    window.makeKeyAndOrderFront(nil)
    NSApplication.shared.activate(ignoringOtherApps: true)
    window.makeFirstResponder(surface)
    installAppObservers()
    reportFocus()
  }

  func updateControl(authorized: Bool, status: WindowControlResult?) {
    controlAuthorized = authorized
    controlResult = status
    guard !reconnecting else { return }
    applyControlLabel()
  }

  private func applyControlLabel() {
    let state: String
    if !controlAuthorized {
      state = "只读"
    } else if let controlResult, controlResult.outcome != .applied {
      let detail = controlResult.message.replacingOccurrences(of: "只读 · ", with: "")
      state = detail.isEmpty ? "只读" : "只读 · \(detail)"
    } else {
      state = "可操作"
    }
    sourceLabel.stringValue = "来源 \(peer) · \(state)"
  }

  func beginReconnecting() {
    guard !closed else { return }
    reconnecting = true
    decoder.invalidate()
    surface.clear()
    surface.videoSize = .zero
    statusLabel.stringValue = "正在重连…"
    sourceLabel.stringValue = "来源 \(peer) · 正在重连"
    reconnectPanel.isHidden = false
    window.makeFirstResponder(surface)
  }

  func prepareForReconnect(selectedAt: UInt64) {
    measurements = ViewerVideoMeasurements(selectedAt: selectedAt)
    reconnecting = true
    decoder.invalidate()
    surface.clear()
    surface.videoSize = .zero
    statusLabel.stringValue = "正在重连…"
    reconnectPanel.isHidden = false
    window.makeFirstResponder(surface)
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
    reconnectPanel.isHidden = true
    removeAppObservers()
    window.orderOut(nil)
    onClose?()
  }

  func windowWillClose(_ notification: Notification) {
    guard !closed else { return }
    closed = true
    timer?.invalidate()
    timer = nil
    decoder.invalidate()
    surface.clear()
    reconnectPanel.isHidden = true
    removeAppObservers()
    onClose?()
  }

  func windowDidBecomeKey(_ notification: Notification) { reportFocus() }
  func windowDidResignKey(_ notification: Notification) { reportFocus() }
  func windowDidEndLiveResize(_ notification: Notification) {
    onResize?(surface.bounds.size)
  }

  private func reportFocus() {
    guard !closed else { return }
    onFocus?(isFocused)
  }

  @objc private func retryReconnect() { onRetryReconnect?() }
  @objc private func endReconnect() { onEndReconnect?() }

  private func installAppObservers() {
    guard appObservers.isEmpty else { return }
    let center = NotificationCenter.default
    for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification] {
      appObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        DispatchQueue.main.async { self?.reportFocus() }
      })
    }
  }

  private func removeAppObservers() {
    appObservers.forEach(NotificationCenter.default.removeObserver)
    appObservers.removeAll()
  }

  // MARK: - Presentation

  private func present(_ image: CVImageBuffer, pts: CMTime, epoch: UInt64) {
    guard let sample = sampleBuffer(image, pts: pts) else { return }
    DispatchQueue.main.async { [weak self] in
      guard let self, !self.closed, self.canPresent?() == true else { return }
      // Main owns session replacement and presentation; there is no queue hop here.
      guard self.decoder.canPresent(epoch) else { return }
      self.surface.enqueue(sample)
      self.surface.videoSize = CGSize(
        width: CVPixelBufferGetWidth(image), height: CVPixelBufferGetHeight(image))
      let now = VideoStatistics.now()
      if self.measurements.recordEnqueue(at: now) {
        self.reconnecting = false
        self.reconnectPanel.isHidden = true
        self.applyControlLabel()
        self.onFirstPicture?()
        self.publish(at: now)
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
    window.makeFirstResponder(surface)
  }

  private func startTimer() {
    timer?.invalidate()
    timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
      self?.publish(at: VideoStatistics.now())
    }
  }

  private func publish(at now: UInt64) {
    guard let metrics = measurements.snapshot(at: now) else { return }
    onStats?(metrics)
    statusLabel.stringValue = metrics.summary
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
    sourceLabel.font = .systemFont(ofSize: 11)
    sourceLabel.textColor = .secondaryLabelColor
    statusLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    statusLabel.textColor = .secondaryLabelColor

    let labels = NSStackView(views: [name, sourceLabel])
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
    reconnectPanel.translatesAutoresizingMaskIntoConstraints = false
    reconnectPanel.material = .hudWindow
    reconnectPanel.blendingMode = .withinWindow
    reconnectPanel.state = .active
    reconnectPanel.wantsLayer = true
    reconnectPanel.layer?.cornerRadius = 12
    reconnectPanel.isHidden = true
    content.addSubview(reconnectPanel)
    reconnectStack.translatesAutoresizingMaskIntoConstraints = false
    reconnectStack.orientation = .vertical
    reconnectStack.alignment = .centerX
    reconnectStack.spacing = 10
    let reconnectTitle = NSTextField(labelWithString: "正在重连…")
    reconnectTitle.font = .systemFont(ofSize: 15, weight: .semibold)
    let retryButton = NSButton(title: "立即重试", target: self, action: #selector(retryReconnect))
    let endButton = NSButton(title: "结束", target: self, action: #selector(endReconnect))
    let buttons = NSStackView(views: [retryButton, endButton])
    buttons.orientation = .horizontal
    buttons.spacing = 8
    reconnectStack.addArrangedSubview(reconnectTitle)
    reconnectStack.addArrangedSubview(buttons)
    reconnectPanel.addSubview(reconnectStack)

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
      reconnectPanel.centerXAnchor.constraint(equalTo: surface.centerXAnchor),
      reconnectPanel.centerYAnchor.constraint(equalTo: surface.centerYAnchor),
      reconnectPanel.widthAnchor.constraint(greaterThanOrEqualToConstant: 190),
      reconnectStack.topAnchor.constraint(equalTo: reconnectPanel.topAnchor, constant: 16),
      reconnectStack.bottomAnchor.constraint(equalTo: reconnectPanel.bottomAnchor, constant: -16),
      reconnectStack.leadingAnchor.constraint(equalTo: reconnectPanel.leadingAnchor, constant: 18),
      reconnectStack.trailingAnchor.constraint(equalTo: reconnectPanel.trailingAnchor, constant: -18),
    ])
    return content
  }
}

/// AVSampleBufferDisplayLayer decodes nothing itself here: frames arrive already
/// decoded, so the layer only presents them at the right size and scale.
final class VideoSurfaceView: NSView {
  private let display = AVSampleBufferDisplayLayer()
  private var dragStart: CGPoint?
  var videoSize = CGSize.zero
  var onGesture: ((WindowControlAction, CGPoint, CGPoint?) -> Void)?

  override var acceptsFirstResponder: Bool { true }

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

  private var imageRect: CGRect {
    guard videoSize.width > 0, videoSize.height > 0 else { return .zero }
    let scale = min(bounds.width / videoSize.width, bounds.height / videoSize.height)
    let width = videoSize.width * scale
    let height = videoSize.height * scale
    return CGRect(
      x: bounds.midX - width / 2, y: bounds.midY - height / 2, width: width, height: height)
  }

  private func normalized(_ event: NSEvent) -> CGPoint? {
    let rect = imageRect
    guard !rect.isEmpty else { return nil }
    let point = convert(event.locationInWindow, from: nil)
    guard rect.contains(point) else { return nil }
    return CGPoint(
      x: (point.x - rect.minX) / rect.width,
      y: (rect.maxY - point.y) / rect.height)
  }

  override func mouseDown(with event: NSEvent) {
    window?.makeFirstResponder(self)
    dragStart = normalized(event)
  }

  override func mouseUp(with event: NSEvent) {
    guard let start = dragStart, let end = normalized(event) else {
      dragStart = nil
      return
    }
    dragStart = nil
    if hypot(end.x - start.x, end.y - start.y) < 0.012 {
      onGesture?(.click, end, nil)
    } else {
      onGesture?(.drag, start, end)
    }
  }

  override func scrollWheel(with event: NSEvent) {
    guard event.scrollingDeltaY != 0, let point = normalized(event) else { return }
    onGesture?(event.scrollingDeltaY > 0 ? .scrollUp : .scrollDown, point, nil)
  }

  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
    if flags == .command && event.charactersIgnoringModifiers?.lowercased() == "f" {
      onGesture?(.find, .zero, nil)
      return true
    }
    return super.performKeyEquivalent(with: event)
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
