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
  private let controlButton = NSButton(title: "请求控制", target: nil, action: nil)
  private let reconnectPanel = NSVisualEffectView()
  private let reconnectStack = NSStackView()
  private var measurements: ViewerVideoMeasurements
  private var timer: Timer?
  private var closed = false
  private var control = ViewerControlState()
  private var reconnecting = false
  private var acknowledgedRemoteAspect: CGFloat?
  private var appObservers: [NSObjectProtocol] = []

  var canPresent: (@MainActor () -> Bool)?
  var onFirstPicture: (() -> Void)?
  var onClose: (() -> Void)?
  var onStats: ((VideoMetrics) -> Void)?
  var onGesture: ((WindowControlAction, CGPoint, CGPoint?) -> Void)?
  var onRequestControl: (() -> Void)?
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
    // Keep the minimum small enough to honor compact source windows after resize.
    window.contentMinSize = NSSize(
      width: 160, height: 120 + ViewerVideoLayout.headerHeight)
    window.contentView = makeContent()
    applyControlState()
    surface.onGesture = { [weak self] action, start, end in
      guard let self, self.control.authorized else { return }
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

  func activate() {
    window.makeKeyAndOrderFront(nil)
    NSApplication.shared.activate(ignoringOtherApps: true)
    window.makeFirstResponder(surface)
    reportFocus()
  }

  func updateControl(_ state: ViewerControlState) {
    control = state
    applyControlState()
  }

  private func applyControlState() {
    applyControlLabel()
    applyControlButton()
  }

  private func applyControlLabel() {
    let state: String
    if reconnecting {
      state = "正在重连"
    } else if !control.authorized {
      state = control.requested ? "只读 · 等待源机批准" : "只读"
    } else if let status = control.status, status.isRealFailure {
      let detail = status.readOnlyDetail
      state = detail.isEmpty ? "只读" : "只读 · \(detail)"
    } else if isFocused {
      state = "可操作 · 点击画面控制"
    } else {
      state = "可操作 · 点击此窗口激活"
    }
    sourceLabel.stringValue = "来源 \(peer) · \(state)"
  }

  private func applyControlButton() {
    let showRequest = !reconnecting && !control.authorized && control.canRequest
      && !control.requested
    let showWaiting = !reconnecting && !control.authorized && control.requested
    if showRequest {
      controlButton.title = "请求控制"
      controlButton.isEnabled = true
      controlButton.isHidden = false
    } else if showWaiting {
      controlButton.title = "等待源机批准"
      controlButton.isEnabled = false
      controlButton.isHidden = false
    } else {
      controlButton.isHidden = true
      controlButton.isEnabled = false
    }
  }

  func beginReconnecting() {
    guard !closed else { return }
    reconnecting = true
    acknowledgedRemoteAspect = nil
    decoder.invalidate()
    surface.clear()
    surface.videoSize = .zero
    statusLabel.stringValue = "正在重连…"
    applyControlState()
    reconnectPanel.isHidden = false
    window.makeFirstResponder(surface)
  }

  func prepareForReconnect(selectedAt: UInt64) {
    measurements = ViewerVideoMeasurements(selectedAt: selectedAt)
    reconnecting = true
    acknowledgedRemoteAspect = nil
    decoder.invalidate()
    surface.clear()
    surface.videoSize = .zero
    statusLabel.stringValue = "正在重连…"
    applyControlState()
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

  func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
    // A read-only viewer cannot resize the source window, so another aspect
    // would only add black bars. Keep the picture aspect until control is granted.
    guard !control.authorized, surface.videoSize.width > 0, surface.videoSize.height > 0,
      let content = window.contentView
    else { return frameSize }
    let chrome = window.frame.height - content.bounds.height
    let height = max(frameSize.height, window.contentMinSize.height + chrome)
    let surfaceHeight = height - chrome - ViewerVideoLayout.headerHeight
    guard surfaceHeight > 0 else { return frameSize }
    let aspect = surface.videoSize.width / surface.videoSize.height
    return NSSize(
      width: max(window.contentMinSize.width, surfaceHeight * aspect), height: height)
  }

  private func reportFocus() {
    guard !closed else { return }
    applyControlLabel()
    onFocus?(isFocused)
  }

  @objc private func requestControl() { onRequestControl?() }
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
    let pixelSize = CGSize(
      width: CVPixelBufferGetWidth(image), height: CVPixelBufferGetHeight(image))
    DispatchQueue.main.async { [weak self] in
      guard let self, !self.closed, self.canPresent?() == true else { return }
      // Main owns session replacement and presentation; there is no queue hop here.
      guard self.decoder.canPresent(epoch) else { return }
      self.surface.enqueue(sample)
      let now = VideoStatistics.now()
      if self.measurements.recordEnqueue(at: now) {
        self.surface.videoSize = pixelSize
        self.reconnecting = false
        self.reconnectPanel.isHidden = true
        self.applyControlState()
        self.onFirstPicture?()
        self.publish(at: now)
        self.sizeToVideo(
          width: Int(pixelSize.width), height: Int(pixelSize.height), center: true)
        self.window.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
        self.startTimer()
      } else if pixelSize != self.surface.videoSize {
        let previous = self.surface.videoSize
        let matchesAcknowledged = self.matchesAcknowledgedAspect(pixelSize)
        self.surface.videoSize = pixelSize
        if matchesAcknowledged {
          self.acknowledgedRemoteAspect = nil
        } else if ViewerVideoLayout.needsAspectUpdate(current: previous, next: pixelSize) {
          self.sizeToVideo(
            width: Int(pixelSize.width), height: Int(pixelSize.height), center: false)
        }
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

  private func sizeToVideo(width: Int, height: Int, center: Bool) {
    acknowledgedRemoteAspect = nil
    let screen = window.screen ?? NSScreen.main
    let visible = screen?.visibleFrame ?? .zero
    let scale = screen?.backingScaleFactor ?? 2
    let content = ViewerVideoLayout.contentSize(
      videoPixels: CGSize(width: width, height: height),
      backingScale: scale, visibleFrame: visible.size)
    guard content.width > 0, content.height > 0 else { return }
    applyContentSize(content, center: center)
  }

  private func matchesAcknowledgedAspect(_ size: CGSize) -> Bool {
    guard let acknowledged = acknowledgedRemoteAspect,
      size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0
    else { return false }
    return !ViewerVideoLayout.needsAspectUpdate(
      current: CGSize(width: acknowledged, height: 1), next: size)
  }

  /// Applies the actual window size reported by the source after a resize.
  func applyRemoteSize(width: Double, height: Double) {
    guard width.isFinite, height.isFinite, width >= 160, height >= 120 else { return }
    let visible = (window.screen ?? NSScreen.main)?.visibleFrame ?? .zero
    let content = ViewerVideoLayout.contentSize(
      videoPixels: CGSize(width: width, height: height), backingScale: 1,
      visibleFrame: visible.size)
    guard content.width > 0, content.height > 0 else { return }
    // The next decoded frame may be capped by capture limits; remember the
    // acknowledged aspect so a matching frame does not shrink the window.
    acknowledgedRemoteAspect = CGFloat(width / height)
    applyContentSize(content, center: false)
  }

  private func applyContentSize(_ content: CGSize, center: Bool) {
    let visible = (window.screen ?? NSScreen.main)?.visibleFrame ?? .zero
    let oldFrame = window.frame
    window.setContentSize(content)
    let newFrame = window.frame
    var origin = newFrame.origin
    if center, visible.width > 0, visible.height > 0 {
      origin = CGPoint(
        x: visible.midX - newFrame.width / 2,
        y: visible.midY - newFrame.height / 2)
    } else if !center {
      origin = CGPoint(x: oldFrame.minX, y: oldFrame.maxY - newFrame.height)
    }
    if visible.width > 0, visible.height > 0 {
      origin.x = min(max(origin.x, visible.minX), max(visible.minX, visible.maxX - newFrame.width))
      origin.y = min(max(origin.y, visible.minY), max(visible.minY, visible.maxY - newFrame.height))
    }
    window.setFrame(NSRect(origin: origin, size: newFrame.size), display: true)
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
    statusLabel.lineBreakMode = .byTruncatingTail

    controlButton.target = self
    controlButton.action = #selector(requestControl)
    controlButton.controlSize = .small
    controlButton.font = .systemFont(ofSize: 11)
    controlButton.setContentHuggingPriority(.required, for: .horizontal)
    controlButton.isHidden = true
    let headerTrailing = NSStackView(views: [controlButton, statusLabel])
    headerTrailing.orientation = .horizontal
    headerTrailing.alignment = .centerY
    headerTrailing.spacing = 10
    headerTrailing.detachesHiddenViews = true

    let labels = NSStackView(views: [name, sourceLabel])
    labels.orientation = .vertical
    labels.alignment = .leading
    labels.spacing = 1

    for view in [header, badge, labels, controlButton, statusLabel, headerTrailing] as [NSView] {
      view.translatesAutoresizingMaskIntoConstraints = false
    }
    content.addSubview(header)
    header.addSubview(badge)
    header.addSubview(labels)
    header.addSubview(headerTrailing)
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
      header.heightAnchor.constraint(equalToConstant: ViewerVideoLayout.headerHeight),
      badge.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 14),
      badge.centerYAnchor.constraint(equalTo: header.centerYAnchor),
      badge.widthAnchor.constraint(equalToConstant: 28),
      badge.heightAnchor.constraint(equalToConstant: 28),
      labels.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 10),
      labels.centerYAnchor.constraint(equalTo: header.centerYAnchor),
      labels.trailingAnchor.constraint(
        lessThanOrEqualTo: headerTrailing.leadingAnchor, constant: -12),
      headerTrailing.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -14),
      headerTrailing.centerYAnchor.constraint(equalTo: header.centerYAnchor),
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

/// Pure layout math for sizing the viewer around the decoded picture. The
/// header is chrome and is added after scaling the video surface.
nonisolated enum ViewerVideoLayout {
  static let headerHeight: CGFloat = 44

  static func contentSize(
    videoPixels: CGSize, backingScale: CGFloat, visibleFrame: CGSize
  ) -> CGSize {
    guard backingScale.isFinite, backingScale > 0,
      videoPixels.width.isFinite, videoPixels.height.isFinite,
      visibleFrame.width.isFinite, visibleFrame.height.isFinite
    else { return .zero }
    let surface = CGSize(
      width: videoPixels.width / backingScale,
      height: videoPixels.height / backingScale)
    guard surface.width > 0, surface.height > 0 else { return .zero }
    let limit = CGSize(
      width: max(360, visibleFrame.width * 0.86),
      height: max(280, visibleFrame.height * 0.86))
    let ratio = min(
      1, min(limit.width / surface.width, (limit.height - headerHeight) / surface.height))
    guard ratio.isFinite, ratio > 0 else { return .zero }
    return CGSize(
      width: surface.width * ratio,
      height: surface.height * ratio + headerHeight)
  }

  /// A decoded size change only needs a window resize when the picture aspect changes.
  static func needsAspectUpdate(current: CGSize, next: CGSize) -> Bool {
    guard next.width.isFinite, next.height.isFinite,
      next.width > 0, next.height > 0
    else { return false }
    guard current.width.isFinite, current.height.isFinite,
      current.width > 0, current.height > 0
    else { return true }
    let currentAspect = current.width / current.height
    let nextAspect = next.width / next.height
    let tolerance = max(currentAspect, nextAspect) * 0.005
    return abs(currentAspect - nextAspect) > tolerance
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
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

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
