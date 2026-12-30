import AVFoundation
import AppKit
import CoreMedia
import SwiftUI

/// Show connection progress immediately, then size to the source on first decode.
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
  private let zoomButton = NSPopUpButton(frame: .zero, pullsDown: false)
  private let reconnectPanel = NSVisualEffectView()
  private let reconnectStack = NSStackView()
  private var measurements: ViewerVideoMeasurements
  private var timer: Timer?
  private var closed = false
  private var control = ViewerControlState()
  private var reconnecting = false
  private var zoom = ViewerZoom.automatic
  private(set) var pictureMicros: Int64?
  var pictureSize: CGSize? { geometryIsLive ? logicalSize : nil }
  private var logicalSize: CGSize?
  private var geometryIsLive = false
  private var hasPresented = false
  private var acknowledgedRemoteAspect: CGFloat?
  private var customZoomItem: NSMenuItem?
  private var lastLayoutFitFraction = ViewerVideoLayout.manualFitFraction
  private var appObservers: [NSObjectProtocol] = []
  #if ORIEL_TESTING
  private var focusedOverrideForTesting: Bool?
  private var visibleFrameOverrideForTesting: NSRect?
  #endif

  var canPresent: (@MainActor () -> Bool)?
  var onFirstPicture: (() -> Void)?
  var onClose: (() -> Void)?
  var onStats: ((VideoMetrics) -> Void)?
  var onPointerDown: (() -> Void)? {
    didSet { surface.onPointerDown = onPointerDown }
  }
  var onGesture: ((WindowControlAction, CGPoint, CGPoint?, Int) -> Void)?
  var onRequestControl: (() -> Void)?
  var onResize: ((CGSize) -> Void)?
  var onFocus: ((Bool) -> Void)?
  var onRetryReconnect: (() -> Void)?
  var onEndReconnect: (() -> Void)?

  #if ORIEL_TESTING
  /// Keeps headless checks from ordering windows or activating the app.
  static var suppressPresentation = false
  #endif

  var isFocused: Bool {
    #if ORIEL_TESTING
    if let focusedOverrideForTesting { return focusedOverrideForTesting }
    if Self.suppressPresentation { return false }
    #endif
    return window.isKeyWindow && NSApplication.shared.isActive
  }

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
    sourceLabel.stringValue = "只读"
    window.isReleasedWhenClosed = false
    window.delegate = self
    window.titlebarAppearsTransparent = false
    // Keep the minimum at the header's required width and a compact picture
    // height; drag limits and layout clamping share the same floor.
    window.contentMinSize = NSSize(
      width: ViewerVideoLayout.minimumSurfaceSize.width,
      height: ViewerVideoLayout.minimumSurfaceSize.height + ViewerVideoLayout.headerHeight)
    configureZoomButton()
    window.contentView = makeContent()
    applyControlState()
    surface.onGesture = { [weak self] action, start, end, clickCount in
      guard let self, self.control.authorized else { return }
      if self.isFocused {
        self.onGesture?(action, start, end, clickCount)
      } else if self.window.isKeyWindow {
        // The click that activates the app can deliver mouseUp before
        // didBecomeActive; retry on the next turn so the first click is not lost.
        DispatchQueue.main.async { [weak self] in
          guard let self, !self.closed, self.control.authorized, self.isFocused else { return }
          self.onGesture?(action, start, end, clickCount)
        }
      }
    }
    decoder.onFrame = { [weak self] image, pts, frame, epoch in
      self?.present(image, pts: pts, epoch: epoch, micros: frame.sentMicros)
    }
  }

  func show() {
    #if ORIEL_TESTING
    if Self.suppressPresentation { return }
    #endif
    window.center()
    window.makeKeyAndOrderFront(nil)
    NSApplication.shared.activate(ignoringOtherApps: true)
    window.makeFirstResponder(surface)
    installAppObservers()
    reportFocus()
  }

  func activate() {
    #if ORIEL_TESTING
    if Self.suppressPresentation { return }
    #endif
    window.makeKeyAndOrderFront(nil)
    NSApplication.shared.activate(ignoringOtherApps: true)
    window.makeFirstResponder(surface)
    reportFocus()
  }

  func updateControl(_ state: ViewerControlState) {
    if state.authorized != control.authorized { surface.cancelGesture() }
    control = state
    applyControlState()
  }

  private func applyControlState() {
    statusLabel.isHidden = reconnecting || control.status?.isRealFailure == true
    applyControlLabel()
    applyControlButton()
  }

  private func applyControlLabel() {
    var state: String
    var failure = false
    if !control.authorized {
      state = control.requested ? "只读 · 等待源机批准" : "只读"
    } else if let status = control.status, status.isRealFailure {
      let detail = status.readOnlyDetail
      state = detail.isEmpty ? "只读" : "只读 · \(detail)"
      failure = true
    } else if isFocused {
      state = "可操作 · 点击画面控制"
    } else {
      state = "可操作 · 点击此窗口激活"
    }
    sourceLabel.isHidden = reconnecting && !failure
    sourceLabel.stringValue = state
    sourceLabel.toolTip = state
    sourceLabel.textColor = failure ? .systemOrange : .secondaryLabelColor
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
      controlButton.title = "待批准"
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
    hasPresented = false
    geometryIsLive = false
    pictureMicros = nil
    acknowledgedRemoteAspect = nil
    decoder.invalidate()
    surface.clear()
    surface.videoSize = .zero
    applyControlState()
    reconnectPanel.isHidden = false
    window.makeFirstResponder(surface)
  }

  func prepareForReconnect(selectedAt: UInt64) {
    measurements = ViewerVideoMeasurements(selectedAt: selectedAt)
    statusLabel.stringValue = "连接中…"
    statusLabel.toolTip = nil
    beginReconnecting()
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
    let content = windowContentSize
    let surfaceSize = CGSize(
      width: content.width,
      height: max(0, content.height - ViewerVideoLayout.headerHeight))
    guard surfaceSize.width > 0, surfaceSize.height > 0 else { return }
    if ViewerResizePolicy.resizesRemoteWindow(
      zoom: zoom, authorized: control.authorized, focused: isFocused)
    {
      // An authorized, focused automatic viewer resizes the remote window to match.
      onResize?(surfaceSize)
      return
    }
    // Read-only viewers, manual zoom and unfocused drags scale only the
    // picture; keep the remote window untouched and adopt the dragged scale.
    guard let logical = pictureLogicalSize else { return }
    let scale = min(surfaceSize.width / logical.width, surfaceSize.height / logical.height)
    guard scale.isFinite, scale > 0 else { return }
    zoom = .custom(scale)
    applyPictureLayout(center: false)
  }

  func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
    // Share the release predicate so the drag shape and release behavior cannot
    // disagree when focus changes.
    if ViewerResizePolicy.resizesRemoteWindow(
      zoom: zoom, authorized: control.authorized, focused: isFocused)
    {
      // An authorized automatic viewer resizes the remote window to match; keep
      // the drag inside the source's accepted size range and header width.
      let minWidth = ViewerVideoLayout.minimumSurfaceSize.width
      let minHeight = 160 + titlebarHeight + ViewerVideoLayout.headerHeight
      let maxHeight = 4096 + titlebarHeight + ViewerVideoLayout.headerHeight
      return NSSize(
        width: min(4096, max(minWidth, frameSize.width)),
        height: min(maxHeight, max(minHeight, frameSize.height)))
    }
    // Manual zoom and read-only or unfocused drags scale the picture instead,
    // so keep its aspect and avoid black bars. The axis moved most drives the
    // scale, so dragging a side edge works as well as a corner. The minimum
    // frame matches the minimum layout so releasing the drag does not jump;
    // extreme aspect ratios stay at the screen fit and letterbox the picture.
    guard let logical = pictureLogicalSize else { return frameSize }
    let size = ViewerVideoLayout.dragFrame(
      proposed: frameSize, current: window.frame.size, logicalPoints: logical,
      visibleFrame: visibleFrame.size, chromeHeight: titlebarHeight)
    return NSSize(width: size.width, height: size.height)
  }

  private var windowContentSize: CGSize {
    window.contentRect(forFrameRect: window.frame).size
  }

  private var titlebarHeight: CGFloat {
    max(0, window.frame.height - windowContentSize.height)
  }

  private func viewerBackingScale() -> CGFloat {
    let scale = (window.screen ?? NSScreen.main)?.backingScaleFactor ?? 2
    return scale > 0 ? scale : 2
  }

  private var visibleFrame: NSRect {
    #if ORIEL_TESTING
    if let visibleFrameOverrideForTesting { return visibleFrameOverrideForTesting }
    #endif
    return (window.screen ?? NSScreen.main)?.visibleFrame ?? .zero
  }

  private var pictureLogicalSize: CGSize? {
    if let logicalSize, logicalSize.width > 0, logicalSize.height > 0 {
      return logicalSize
    }
    if surface.videoSize.width > 0, surface.videoSize.height > 0 {
      let scale = viewerBackingScale()
      let logical = CGSize(
        width: surface.videoSize.width / scale, height: surface.videoSize.height / scale)
      if logical.width > 0, logical.height > 0 { return logical }
    }
    return nil
  }

  private func reportFocus() {
    guard !closed else { return }
    applyControlLabel()
    onFocus?(isFocused)
  }

  @objc private func requestControl() { onRequestControl?() }
  @objc private func retryReconnect() { onRetryReconnect?() }
  @objc private func endReconnect() { onEndReconnect?() }

  @objc private func zoomSelectionChanged(_ sender: NSPopUpButton) {
    let tag = sender.selectedTag()
    if tag == 0 {
      zoom = .automatic
    } else if tag > 0 {
      zoom = .custom(CGFloat(tag) / 100)
    } else {
      // The custom item already reflects the current dragged scale.
      return
    }
    applyPictureLayout(center: false)
  }

  private func configureZoomButton() {
    zoomButton.controlSize = .small
    zoomButton.font = .systemFont(ofSize: 11)
    zoomButton.target = self
    zoomButton.action = #selector(zoomSelectionChanged(_:))
    zoomButton.setContentHuggingPriority(.required, for: .horizontal)
    zoomButton.addItem(withTitle: "自动")
    zoomButton.item(at: 0)?.tag = 0
    for percent in [50, 75, 100, 125, 150, 200] {
      zoomButton.addItem(withTitle: "\(percent)%")
      zoomButton.lastItem?.tag = percent
    }
    zoomButton.addItem(withTitle: "自定义")
    customZoomItem = zoomButton.lastItem
    customZoomItem?.tag = -1
    customZoomItem?.isEnabled = false
    zoomButton.toolTip = "缩放比例 · 100% 为源窗口逻辑尺寸"
    zoomButton.selectItem(at: 0)
  }

  private func refreshZoomButton(requestedScale: CGFloat, effectiveScale: CGFloat) {
    guard requestedScale.isFinite, requestedScale > 0 else { return }
    let requestedPercent = max(10, min(999, Int((requestedScale * 100).rounded())))
    let effectivePercent = max(10, min(999, Int((effectiveScale * 100).rounded())))
    if zoom.isAutomatic {
      zoomButton.selectItem(at: 0)
      customZoomItem?.title = "自定义"
      customZoomItem?.isEnabled = false
      zoomButton.toolTip = "缩放比例 · 自动（当前 \(effectivePercent)%）"
      return
    }
    let index = zoomButton.indexOfItem(withTag: requestedPercent)
    if index >= 0, index < zoomButton.numberOfItems {
      // Drop any stale dragged percentage so selecting it later is not a no-op.
      customZoomItem?.title = "自定义"
      customZoomItem?.isEnabled = false
      zoomButton.selectItem(at: index)
    } else {
      customZoomItem?.title = "\(requestedPercent)%"
      customZoomItem?.isEnabled = true
      if let customZoomItem { zoomButton.select(customZoomItem) }
    }
    zoomButton.toolTip =
      effectivePercent == requestedPercent
      ? "缩放比例 · \(requestedPercent)%（100% 为源窗口逻辑尺寸）"
      : "缩放比例 · 已选 \(requestedPercent)%，受屏幕或最小窗口尺寸限制实际 \(effectivePercent)%"
  }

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

  private func present(_ image: CVImageBuffer, pts: CMTime, epoch: UInt64, micros: Int64) {
    guard let sample = sampleBuffer(image, pts: pts) else { return }
    let pixelSize = CGSize(
      width: CVPixelBufferGetWidth(image), height: CVPixelBufferGetHeight(image))
    DispatchQueue.main.async { [weak self] in
      guard let self, !self.closed, self.canPresent?() == true else { return }
      // Main owns session replacement and presentation; there is no queue hop here.
      guard self.decoder.canPresent(epoch) else { return }
      self.pictureMicros = micros
      self.surface.enqueue(sample)
      let now = VideoStatistics.now()
      if self.measurements.recordEnqueue(at: now) {
        self.surface.videoSize = pixelSize
        self.hasPresented = true
        if !self.geometryIsLive || self.logicalSize == nil {
          let scale = self.viewerBackingScale()
          self.logicalSize = CGSize(
            width: pixelSize.width / scale, height: pixelSize.height / scale)
        }
        self.reconnecting = false
        self.reconnectPanel.isHidden = true
        self.applyControlState()
        self.onFirstPicture?()
        self.publish(at: now)
        self.applyPictureLayout(
          center: true, pixelSize: pixelSize,
          fitFraction: self.zoom.isAutomatic
            ? ViewerVideoLayout.autoFitFraction : ViewerVideoLayout.manualFitFraction)
        self.window.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
        self.startTimer()
      } else if pixelSize != self.surface.videoSize {
        let previous = self.surface.videoSize
        self.surface.videoSize = pixelSize
        if self.geometryIsLive {
          // New sources send logical geometry when the capture size changes;
          // wait for it instead of deriving scale from capped frame pixels.
          return
        }
        if self.matchesAcknowledgedAspect(pixelSize) {
          self.acknowledgedRemoteAspect = nil
          return
        }
        let scale = self.viewerBackingScale()
        let logical = CGSize(width: pixelSize.width / scale, height: pixelSize.height / scale)
        self.logicalSize = logical
        if ViewerVideoLayout.needsAspectUpdate(current: previous, next: pixelSize) {
          self.applyPictureLayout(center: false, pixelSize: pixelSize)
        }
      }
    }
  }

  private func matchesAcknowledgedAspect(_ size: CGSize) -> Bool {
    guard let acknowledged = acknowledgedRemoteAspect,
      size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0
    else { return false }
    return !ViewerVideoLayout.needsAspectUpdate(
      current: CGSize(width: acknowledged, height: 1), next: size)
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

  /// Applies logical geometry reported by the source. It is authoritative for
  /// window sizing because frame pixels can be capped and display scales differ.
  func updateGeometry(_ geometry: SourceVideoGeometry) {
    guard geometry.isValid else { return }
    let changed = logicalSize != geometry.logicalSize
    logicalSize = geometry.logicalSize
    geometryIsLive = true
    acknowledgedRemoteAspect = nil
    guard hasPresented, changed else { return }
    applyPictureLayout(center: false)
  }

  /// Applies the actual logical frame size reported by the source after resize.
  func applyRemoteSize(width: Double, height: Double) {
    guard width.isFinite, height.isFinite, width >= 160, height >= 120 else { return }
    logicalSize = CGSize(width: width, height: height)
    if !geometryIsLive {
      // Older sources report no live geometry; remember the acknowledged
      // aspect so the matching frame does not shrink the window again.
      acknowledgedRemoteAspect = CGFloat(width / height)
    }
    guard hasPresented else { return }
    applyPictureLayout(center: false)
  }

  /// Snaps the window back to the picture layout in effect before the drag.
  func restorePictureLayout() {
    guard hasPresented else { return }
    applyPictureLayout(center: false, fitFraction: lastLayoutFitFraction)
  }

  private func applyPictureLayout(
    center: Bool, pixelSize: CGSize? = nil, fitFraction: CGFloat? = nil
  ) {
    let pixels = pixelSize ?? surface.videoSize
    let scale = viewerBackingScale()
    let logical: CGSize
    if let logicalSize, logicalSize.width > 0, logicalSize.height > 0 {
      logical = logicalSize
    } else if pixels.width > 0, pixels.height > 0 {
      logical = CGSize(width: pixels.width / scale, height: pixels.height / scale)
    } else {
      return
    }
    let visible = visibleFrame
    // After the first picture the user may have chosen a size (or the source
    // may have resized); use the full visible screen so the window does not
    // snap back when a layout is re-applied.
    let fit = fitFraction ?? ViewerVideoLayout.manualFitFraction
    let result = ViewerVideoLayout.result(
      logicalPoints: logical, requestedScale: zoom.requestedScale,
      fitFraction: fit, visibleFrame: visible.size,
      chromeHeight: titlebarHeight)
    guard result.contentSize.width > 0, result.contentSize.height > 0 else { return }
    lastLayoutFitFraction = fit
    applyContentSize(result.contentSize, center: center)
    refreshZoomButton(
      requestedScale: zoom.requestedScale, effectiveScale: result.effectiveScale)
  }

  private func applyContentSize(_ content: CGSize, center: Bool) {
    let visible = visibleFrame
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
    guard !reconnecting else { return }
    onStats?(metrics)
    showMetrics(metrics)
  }

  private func showMetrics(_ metrics: VideoMetrics) {
    guard case let .receiver(fps, first) = metrics else { return }
    let rate = fps.map { String(format: "入队 %.0f fps", $0) } ?? "入队 — fps"
    statusLabel.stringValue = rate + String(format: "\n首帧入队 %.0f ms", first)
    statusLabel.toolTip = metrics.summary
  }
  // MARK: - Content

  private func makeContent() -> NSView {
    let content = NSView()
    let header = NSVisualEffectView()
    header.material = .titlebar
    header.blendingMode = .withinWindow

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
    name.lineBreakMode = .byTruncatingMiddle
    name.toolTip = name.stringValue
    sourceLabel.lineBreakMode = .byTruncatingTail
    sourceLabel.font = .systemFont(ofSize: 11)
    sourceLabel.textColor = .secondaryLabelColor
    statusLabel.maximumNumberOfLines = 2
    statusLabel.alignment = .right
    statusLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    statusLabel.textColor = .secondaryLabelColor
    statusLabel.lineBreakMode = .byTruncatingTail

    statusLabel.setContentCompressionResistancePriority(.init(260), for: .horizontal)
    controlButton.setContentCompressionResistancePriority(.required, for: .horizontal)
    zoomButton.setAccessibilityLabel("画面缩放")
    controlButton.target = self
    controlButton.action = #selector(requestControl)
    controlButton.controlSize = .small
    controlButton.font = .systemFont(ofSize: 11)
    controlButton.setContentHuggingPriority(.required, for: .horizontal)
    controlButton.isHidden = true
    let headerTrailing = NSStackView(views: [statusLabel, controlButton, zoomButton])
    headerTrailing.orientation = .horizontal
    headerTrailing.alignment = .centerY
    headerTrailing.spacing = 6
    headerTrailing.detachesHiddenViews = true
    headerTrailing.setVisibilityPriority(.mustHold, for: statusLabel)

    let labels = NSStackView(views: [name, sourceLabel])
    labels.orientation = .vertical
    labels.alignment = .leading
    labels.spacing = 1
    labels.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    sourceLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    zoomButton.setContentCompressionResistancePriority(.required, for: .horizontal)

    for view in [header, badge, labels, zoomButton, controlButton, statusLabel, headerTrailing] as [NSView] {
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

  #if ORIEL_TESTING
  /// Puts a freshly created window into the state after its first picture so
  /// checks can exercise live-resize and restore behavior without a decoder.
  func prepareForTesting(
    logical: CGSize, zoom: ViewerZoom, authorized: Bool, focused: Bool,
    visibleFrame: NSRect
  ) {
    logicalSize = logical
    geometryIsLive = true
    hasPresented = true
    self.zoom = zoom
    control = ViewerControlState(authorized: authorized)
    focusedOverrideForTesting = focused
    visibleFrameOverrideForTesting = visibleFrame
    applyPictureLayout(
      center: true,
      fitFraction: zoom.isAutomatic
        ? ViewerVideoLayout.autoFitFraction : ViewerVideoLayout.manualFitFraction)
  }

  var zoomForTesting: ViewerZoom { zoom }
  var surfaceForTesting: VideoSurfaceView { surface }
  var statsForTesting: NSTextField { statusLabel }
  func showMetricsForTesting(_ metrics: VideoMetrics) { showMetrics(metrics) }
  var controlLabelForTesting: String { sourceLabel.stringValue }
  #endif
}

nonisolated enum ViewerZoom: Equatable {
  case automatic
  case custom(CGFloat)

  var requestedScale: CGFloat {
    switch self {
    case .automatic: return 1
    case .custom(let scale): return scale
    }
  }

  var isAutomatic: Bool { self == .automatic }
}

nonisolated enum ViewerResizePolicy {
  /// Dragging the viewer frame resizes the remote window only in automatic zoom
  /// with authorized control and a focused viewer. Control events are
  /// focus-gated, so manual, read-only and unfocused drags adjust the local
  /// picture instead. Both `windowWillResize` and `windowDidEndLiveResize`
  /// consult this single predicate so the drag and its release always agree.
  static func resizesRemoteWindow(zoom: ViewerZoom, authorized: Bool, focused: Bool) -> Bool {
    zoom.isAutomatic && authorized && focused
  }
}

/// Pure layout math for sizing the viewer around the decoded picture. Sizes
/// are expressed in logical points (the source window's frame size) rather
/// than raw frame pixels, because capture pixels may be capped and the two
/// Macs may use different display backing scales.
nonisolated enum ViewerVideoLayout {
  static let headerHeight: CGFloat = 44
  static let autoFitFraction: CGFloat = 0.86
  static let manualFitFraction: CGFloat = 1.0
  /// Smallest picture surface that keeps the header usable and the picture
  /// visible. Drag limits and layout clamping share this floor.
  static let minimumSurfaceSize = CGSize(width: 260, height: 120)

  struct Result: Equatable {
    let contentSize: CGSize
    let effectiveScale: CGFloat
  }

  /// Smallest scale that keeps the picture at least `minimumSurfaceSize` while
  /// preserving its aspect ratio.
  static func minimumScale(for logicalPoints: CGSize) -> CGFloat {
    guard logicalPoints.width.isFinite, logicalPoints.height.isFinite,
      logicalPoints.width > 0, logicalPoints.height > 0
    else { return 0 }
    return max(
      minimumSurfaceSize.width / logicalPoints.width,
      minimumSurfaceSize.height / logicalPoints.height)
  }

  /// Smallest frame size for a manual/read-only drag of a picture with the
  /// given logical size, clamped so the frame fits the visible area. The
  /// picture keeps its aspect ratio and stays at least `minimumSurfaceSize`
  /// unless the visible area forces a letterboxed fit.
  static func minimumFrameSize(
    logicalPoints: CGSize, visibleFrame: CGSize, chromeHeight: CGFloat
  ) -> CGSize {
    guard logicalPoints.width.isFinite, logicalPoints.height.isFinite,
      logicalPoints.width > 0, logicalPoints.height > 0
    else { return .zero }
    let result = result(
      logicalPoints: logicalPoints, requestedScale: minimumScale(for: logicalPoints),
      fitFraction: manualFitFraction, visibleFrame: visibleFrame, chromeHeight: chromeHeight)
    guard result.contentSize.width > 0, result.contentSize.height > 0 else { return .zero }
    return CGSize(width: result.contentSize.width, height: result.contentSize.height + chromeHeight)
  }

  /// Largest frame size a manual/read-only drag may reach inside the visible area.
  static func maximumFrameSize(
    logicalPoints: CGSize, visibleFrame: CGSize, chromeHeight: CGFloat
  ) -> CGSize {
    guard logicalPoints.width.isFinite, logicalPoints.height.isFinite,
      logicalPoints.width > 0, logicalPoints.height > 0,
      let limits = surfaceLimits(
        fitFraction: manualFitFraction, visibleFrame: visibleFrame, chromeHeight: chromeHeight)
    else { return .zero }
    let fit = min(
      limits.width / logicalPoints.width, limits.height / logicalPoints.height)
    guard fit.isFinite, fit > 0 else { return .zero }
    let result = result(
      logicalPoints: logicalPoints, requestedScale: fit,
      fitFraction: manualFitFraction, visibleFrame: visibleFrame, chromeHeight: chromeHeight)
    guard result.contentSize.width > 0, result.contentSize.height > 0 else { return .zero }
    return CGSize(width: result.contentSize.width, height: result.contentSize.height + chromeHeight)
  }

  /// Frame size for a manual/read-only drag. Normal aspect ratios stay
  /// aspect-locked between the minimum layout and the visible-area fit. Extreme
  /// aspect ratios cannot keep the header minimum width and fit the screen
  /// without letterboxing, so they stay at the single fit size.
  static func dragFrame(
    proposed: CGSize, current: CGSize, logicalPoints: CGSize,
    visibleFrame: CGSize, chromeHeight: CGFloat
  ) -> CGSize {
    guard logicalPoints.width.isFinite, logicalPoints.height.isFinite,
      logicalPoints.width > 0, logicalPoints.height > 0,
      proposed.width.isFinite, proposed.height.isFinite,
      current.width.isFinite, current.height.isFinite,
      visibleFrame.width.isFinite, visibleFrame.height.isFinite,
      chromeHeight.isFinite, chromeHeight >= 0
    else { return proposed }
    let minimum = minimumFrameSize(
      logicalPoints: logicalPoints, visibleFrame: visibleFrame, chromeHeight: chromeHeight)
    let maximum = maximumFrameSize(
      logicalPoints: logicalPoints, visibleFrame: visibleFrame, chromeHeight: chromeHeight)
    guard minimum.width > 0, minimum.height > 0, maximum.width > 0, maximum.height > 0 else {
      return proposed
    }
    if abs(minimum.width - maximum.width) < 0.01,
      abs(minimum.height - maximum.height) < 0.01
    {
      return minimum
    }
    let aspect = logicalPoints.width / logicalPoints.height
    let locked = aspectLockedFrame(
      proposed: proposed, current: current, aspect: aspect,
      minWidth: minimum.width, minHeight: minimum.height, chromeHeight: chromeHeight)
    let maxSurface = CGSize(
      width: maximum.width, height: maximum.height - chromeHeight - headerHeight)
    let lockedSurface = CGSize(
      width: locked.width, height: locked.height - chromeHeight - headerHeight)
    guard maxSurface.width > 0, maxSurface.height > 0,
      lockedSurface.width > 0, lockedSurface.height > 0
    else { return locked }
    if lockedSurface.width > maxSurface.width || lockedSurface.height > maxSurface.height {
      let factor = min(
        maxSurface.width / lockedSurface.width, maxSurface.height / lockedSurface.height)
      return CGSize(
        width: lockedSurface.width * factor,
        height: lockedSurface.height * factor + chromeHeight + headerHeight)
    }
    return locked
  }

  private static func surfaceLimits(
    fitFraction: CGFloat, visibleFrame: CGSize, chromeHeight: CGFloat
  ) -> CGSize? {
    guard fitFraction.isFinite, fitFraction > 0,
      visibleFrame.width.isFinite, visibleFrame.height.isFinite,
      chromeHeight.isFinite, chromeHeight >= 0
    else { return nil }
    let limit = CGSize(
      width: max(360, visibleFrame.width * fitFraction),
      height: max(280, visibleFrame.height * fitFraction))
    let maxSurfaceWidth = limit.width
    let maxSurfaceHeight = limit.height - chromeHeight - headerHeight
    guard maxSurfaceWidth > 0, maxSurfaceHeight > 0 else { return nil }
    return CGSize(width: maxSurfaceWidth, height: maxSurfaceHeight)
  }

  static func result(
    logicalPoints: CGSize, requestedScale: CGFloat, fitFraction: CGFloat,
    visibleFrame: CGSize, chromeHeight: CGFloat
  ) -> Result {
    guard logicalPoints.width.isFinite, logicalPoints.height.isFinite,
      logicalPoints.width > 0, logicalPoints.height > 0,
      requestedScale.isFinite, requestedScale > 0,
      fitFraction.isFinite, fitFraction > 0,
      visibleFrame.width.isFinite, visibleFrame.height.isFinite,
      chromeHeight.isFinite, chromeHeight >= 0,
      let limits = surfaceLimits(
        fitFraction: fitFraction, visibleFrame: visibleFrame, chromeHeight: chromeHeight)
    else { return Result(contentSize: .zero, effectiveScale: 0) }
    let fit = min(limits.width / logicalPoints.width, limits.height / logicalPoints.height)
    guard fit.isFinite, fit > 0 else {
      return Result(contentSize: .zero, effectiveScale: 0)
    }
    let floor = minimumScale(for: logicalPoints)
    // Never shrink below the shared minimum, but never exceed the visible
    // area either: extreme aspect ratios clamp to the screen fit and letterbox
    // the picture inside the minimum surface instead of growing past the screen.
    let scale = min(max(requestedScale, floor), fit)
    let picture = CGSize(
      width: logicalPoints.width * scale, height: logicalPoints.height * scale)
    let surface = CGSize(
      width: min(limits.width, max(minimumSurfaceSize.width, picture.width)),
      height: min(limits.height, max(minimumSurfaceSize.height, picture.height)))
    return Result(
      contentSize: CGSize(width: surface.width, height: surface.height + headerHeight),
      effectiveScale: scale)
  }

  /// Aspect-locked frame size for manual/read-only drags. Whichever axis the
  /// pointer moved more drives the result, so horizontal edges also zoom.
  static func aspectLockedFrame(
    proposed: CGSize, current: CGSize, aspect: CGFloat,
    minWidth: CGFloat, minHeight: CGFloat, chromeHeight: CGFloat
  ) -> CGSize {
    guard aspect.isFinite, aspect > 0, minWidth > 0, minHeight > 0,
      chromeHeight.isFinite, chromeHeight >= 0,
      proposed.width.isFinite, proposed.height.isFinite,
      current.width.isFinite, current.height.isFinite
    else { return proposed }
    let widthDriven = abs(proposed.width - current.width) > abs(proposed.height - current.height)
    if widthDriven {
      let width = max(minWidth, proposed.width)
      let surfaceHeight = max(0, width / aspect)
      let height = max(minHeight, surfaceHeight + chromeHeight + headerHeight)
      let finalSurfaceHeight = max(0, height - chromeHeight - headerHeight)
      return CGSize(width: max(minWidth, finalSurfaceHeight * aspect), height: height)
    }
    let height = max(proposed.height, minHeight)
    let surfaceHeight = max(0, height - chromeHeight - headerHeight)
    guard surfaceHeight > 0 else { return proposed }
    let width = max(minWidth, surfaceHeight * aspect)
    // If the minimum width dominates, grow the height to keep the aspect ratio.
    let finalSurfaceHeight = width / aspect
    return CGSize(
      width: width, height: finalSurfaceHeight + chromeHeight + headerHeight)
  }

  /// Fallback for sources that do not report logical geometry: treat the
  /// frame pixels as 1:1 with the viewer display's physical pixels.
  static func contentSize(
    videoPixels: CGSize, backingScale: CGFloat, visibleFrame: CGSize
  ) -> CGSize {
    guard backingScale.isFinite, backingScale > 0,
      videoPixels.width.isFinite, videoPixels.height.isFinite,
      visibleFrame.width.isFinite, visibleFrame.height.isFinite
    else { return .zero }
    let logical = CGSize(
      width: videoPixels.width / backingScale,
      height: videoPixels.height / backingScale)
    return result(
      logicalPoints: logical, requestedScale: 1, fitFraction: autoFitFraction,
      visibleFrame: visibleFrame, chromeHeight: 0
    ).contentSize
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
  private static let clickTolerance: CGFloat = 6
  private var dragStart: CGPoint?
  private var exceededTolerance = false
  private var gestureRect = CGRect.zero
  var videoSize = CGSize.zero {
    didSet { if oldValue != videoSize { cancelGesture() } }
  }
  var onPointerDown: (() -> Void)?
  var onGesture: ((WindowControlAction, CGPoint, CGPoint?, Int) -> Void)?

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

  private func normalized(_ point: CGPoint, in rect: CGRect) -> CGPoint? {
    guard !rect.isEmpty, rect.contains(point) else { return nil }
    return CGPoint(
      x: (point.x - rect.minX) / rect.width,
      y: (rect.maxY - point.y) / rect.height)
  }

  func cancelGesture() {
    dragStart = nil
    exceededTolerance = false
  }

  override func mouseDown(with event: NSEvent) {
    cancelGesture()
    window?.makeFirstResponder(self)
    gestureRect = imageRect
    let point = convert(event.locationInWindow, from: nil)
    guard gestureRect.contains(point) else { return }
    dragStart = point
    onPointerDown?()
  }

  override func mouseDragged(with event: NSEvent) {
    guard let press = dragStart, !exceededTolerance else { return }
    let point = convert(event.locationInWindow, from: nil)
    exceededTolerance = hypot(point.x - press.x, point.y - press.y) > Self.clickTolerance
  }

  override func mouseUp(with event: NSEvent) {
    guard let press = dragStart else { return }
    let dragged = exceededTolerance
    cancelGesture()
    let release = convert(event.locationInWindow, from: nil)
    guard gestureRect == imageRect,
      let start = normalized(press, in: gestureRect), let end = normalized(release, in: gestureRect)
    else { return }
    if !dragged && hypot(release.x - press.x, release.y - press.y) <= Self.clickTolerance {
      onGesture?(.click, start, nil, event.clickCount)
      return
    }
    onGesture?(.drag, start, end, 1)
  }

  override func scrollWheel(with event: NSEvent) {
    guard event.scrollingDeltaY != 0,
      let point = normalized(convert(event.locationInWindow, from: nil), in: imageRect)
    else { return }
    onGesture?(event.scrollingDeltaY > 0 ? .scrollUp : .scrollDown, point, nil, 1)
  }

  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
    if flags == .command && event.charactersIgnoringModifiers?.lowercased() == "f" {
      onGesture?(.find, .zero, nil, 1)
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
