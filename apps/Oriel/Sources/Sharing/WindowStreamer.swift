import AppKit
import CoreMedia
import ScreenCaptureKit
import VideoToolbox

enum VideoQuality: String, CaseIterable, Identifiable {
  case auto
  case smooth
  case balanced
  case still

  var id: String { rawValue }

  var label: String {
    switch self {
    case .auto: return "自动"
    case .smooth: return "60 fps"
    case .balanced: return "30 fps"
    case .still: return "15 fps"
    }
  }

  var framesPerSecond: Int {
    switch self {
    case .auto, .smooth: return 60
    case .balanced: return 30
    case .still: return 15
    }
  }

  var bitrate: Int {
    switch self {
    case .auto, .smooth: return 10_000_000
    case .balanced: return 6_000_000
    case .still: return 3_000_000
    }
  }

  /// Auto keeps 60 fps while the source app is in front and drops to 30 when
  /// the person is working elsewhere but the shared window is still visible.
  func profile(active: Bool) -> (fps: Int, bitrate: Int) {
    guard self == .auto else { return (framesPerSecond, bitrate) }
    return active ? (60, 10_000_000) : (30, 6_000_000)
  }
}

/// Serializes the final send with revoke/stop, independent of capture teardown.
final class VideoSendGate: @unchecked Sendable {
  private enum State { case starting, open, closed }
  private let lock = NSLock()
  private var state = State.starting
  // Only the latest keyframe can be held during start, never an unbounded queue.
  private var startingKeyframe: (() -> Void)?

  func open() {
    lock.withLock {
      guard state == .starting else { return }
      state = .open
      startingKeyframe?()
      startingKeyframe = nil
    }
  }

  func close() {
    lock.withLock {
      state = .closed
      startingKeyframe = nil
    }
  }

  func send(keyframe: Bool, _ operation: @escaping () -> Void) {
    lock.withLock {
      switch state {
      case .starting: if keyframe { startingKeyframe = operation }
      case .open: operation()
      case .closed: break
      }
    }
  }
}

private struct QualityTarget: Equatable {
  let fps: Int
  let bitrate: Int

  init(_ profile: (fps: Int, bitrate: Int)) {
    fps = profile.fps
    bitrate = profile.bitrate
  }
}

/// Captures one window with ScreenCaptureKit and encodes HEVC with VideoToolbox.
/// The stream starts only after the source explicitly allowed the window and
/// stops as soon as the grant disappears.
final class WindowStreamer: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
  private let window: SCWindow
  private var quality: VideoQuality
  private var qualityQueue = VideoQualityQueue<QualityTarget>()
  private var qualityTask: Task<Void, Never>?
  private let onQualityStatus: (String) -> Void
  private let send: (Data, Bool, Int64) -> Void
  private let failed: (String) -> Void
  private let onStats: (VideoMetrics) -> Void

  private var stream: SCStream?
  private var encoder: VideoEncoder?
  private let sampleQueue = DispatchQueue(label: "dev.oriel.capture")
  private let lock = NSLock()
  private var hasEncoded = false
  private var pendingFrames: UInt64 = 0
  private var pendingBytes: UInt64 = 0
  private var encodeMillis: [Double] = []
  private var startedAt = VideoStatistics.now()
  private var statsTimer: Timer?
  // Capture samples, encoder lifetime and active profile are serial.
  private var stopped = false
  private var profile: (fps: Int, bitrate: Int)
  // SCStream, the pending start and the timer are main-actor owned.
  private var cancelled = false

  init(
    window: SCWindow, quality: VideoQuality,
    send: @escaping (Data, Bool, Int64) -> Void,
    failed: @escaping (String) -> Void,
    onStats: @escaping (VideoMetrics) -> Void,
    onQualityStatus: @escaping (String) -> Void
  ) {
    self.window = window
    self.quality = quality
    self.send = send
    self.failed = failed
    self.onStats = onStats
    self.onQualityStatus = onQualityStatus
    self.profile = quality.profile(active: NSApplication.shared.isActive)
    super.init()
  }

  @MainActor func start() async throws {
    guard #available(macOS 14.2, *) else { throw SharingError.unavailable }
    guard !cancelled else { throw CancellationError() }
    let fps = sampleQueue.sync { profile.fps }
    let configuration = makeConfiguration(fps: fps)
    let filter = SCContentFilter(desktopIndependentWindow: window)
    let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
    try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
    try await stream.startCapture()
    guard !cancelled, !Task.isCancelled else {
      try? await stream.stopCapture()
      throw CancellationError()
    }
    self.stream = stream
    startTimer()
    enqueueQuality(for: quality.profile(active: NSApplication.shared.isActive))
  }

  @MainActor func stop() {
    guard !cancelled else { return }
    cancelled = true
    qualityQueue.cancel()
    qualityTask?.cancel()
    qualityTask = nil
    statsTimer?.invalidate()
    statsTimer = nil
    if let stream { stream.stopCapture { _ in } }
    stream = nil
    sampleQueue.async { [self] in
      stopped = true
      encoder?.invalidate()
      encoder = nil
    }
  }

  @MainActor func updateQuality(_ quality: VideoQuality) {
    self.quality = quality
    enqueueQuality(for: quality.profile(active: NSApplication.shared.isActive))
  }

  @MainActor func applicationActivationChanged(active: Bool) {
    guard quality == .auto else { return }
    enqueueQuality(for: quality.profile(active: active))
  }

  @MainActor private func enqueueQuality(for profile: (fps: Int, bitrate: Int)) {
    guard !cancelled else { return }
    qualityQueue.select(QualityTarget(profile))
    onQualityStatus("正在应用档位…")
    applyNextQuality()
  }

  @MainActor private func applyNextQuality() {
    guard !cancelled, qualityTask == nil, let stream,
          sampleQueue.sync(execute: { encoder != nil }),
          let request = qualityQueue.next()
    else { return }
    qualityTask = Task { [weak self] in
      guard let self else { return }
      let target = request.value
      let configuration = self.makeConfiguration(fps: target.fps)
      var applied = false
      if (try? await stream.updateConfiguration(configuration)) != nil,
         !self.cancelled, !Task.isCancelled, self.stream === stream {
        applied = self.sampleQueue.sync {
          guard let encoder = self.encoder else { return false }
          let profile = (fps: target.fps, bitrate: target.bitrate)
          guard encoder.update(profile: profile) else { return false }
          self.profile = profile
          return true
        }
      }
      guard !self.cancelled, !Task.isCancelled, self.stream === stream else { return }
      let latest = self.qualityQueue.complete(request)
      self.qualityTask = nil
      if latest {
        self.onQualityStatus(applied
          ? "已设置采集上限 \(target.fps) fps · 编码目标 \(target.bitrate / 1_000_000) Mbps"
          : "档位未完全应用，实际参数可能仍为上一档")
      }
      self.applyNextQuality()
    }
  }

  @MainActor private func makeConfiguration(fps: Int) -> SCStreamConfiguration {
    let scale = NSScreen.main?.backingScaleFactor ?? 2
    let width = min(2560, max(320, Int(window.frame.width * scale)))
    let height = min(1600, max(200, Int(window.frame.height * scale)))
    let configuration = SCStreamConfiguration()
    configuration.width = width
    configuration.height = height
    configuration.pixelFormat = kCVPixelFormatType_32BGRA
    configuration.colorSpaceName = CGColorSpace.sRGB
    configuration.minimumFrameInterval = CMTime(
      value: 1, timescale: CMTimeScale(fps))
    configuration.queueDepth = 3
    configuration.showsCursor = false
    configuration.ignoreShadowsSingleWindow = true
    configuration.scalesToFit = true
    configuration.preservesAspectRatio = true
    configuration.capturesAudio = false
    if #available(macOS 14.2, *) { configuration.includeChildWindows = false }
    return configuration
  }

  // MARK: - SCStreamOutput

  func stream(
    _ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
    of type: SCStreamOutputType
  ) {
    guard type == .screen, !stopped, sampleBuffer.isValid else { return }
    guard
      let attachments = CMSampleBufferGetSampleAttachmentsArray(
        sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
      let raw = attachments.first?[.status] as? Int,
      SCFrameStatus(rawValue: raw) == .complete,
      let buffer = CMSampleBufferGetImageBuffer(sampleBuffer)
    else { return }
    if encoder == nil {
      encoder = VideoEncoder(
        width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer),
        profile: profile, send: send,
        onEncoded: { [weak self] millis, byteCount in self?.record(millis, byteCount) })
      DispatchQueue.main.async { [weak self] in self?.applyNextQuality() }
    }
    encoder?.encode(buffer, pts: CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
  }

  func stream(_ stream: SCStream, didStopWithError error: Error) {
    sampleQueue.async { [self] in
      guard !stopped else { return }
      stopped = true
      failed("窗口画面已结束 · \(error.localizedDescription)")
    }
  }

  private func record(_ millis: Double, _ byteCount: Int) {
    lock.lock()
    pendingFrames += 1
    pendingBytes += UInt64(byteCount)
    encodeMillis.append(millis)
    if encodeMillis.count > 120 { encodeMillis.removeFirst(encodeMillis.count - 120) }
    lock.unlock()
  }

  private func startTimer() {
    statsTimer?.invalidate()
    lock.withLock {
      pendingFrames = 0
      pendingBytes = 0
      encodeMillis.removeAll(keepingCapacity: true)
    }
    startedAt = VideoStatistics.now()
    statsTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
      self?.publish()
    }
  }

  private func publish() {
    let now = VideoStatistics.now()
    let elapsed = VideoStatistics.seconds(from: startedAt, to: now)
    guard elapsed > 0 else { return }
    let (frameCount, byteCount, samples) = lock.withLock {
      let values = (pendingFrames, pendingBytes, encodeMillis)
      pendingFrames = 0
      pendingBytes = 0
      return values
    }
    startedAt = now
    hasEncoded = hasEncoded || frameCount > 0
    guard hasEncoded else { return }
    onStats(.source(
      encodedFPS: Double(frameCount) / elapsed,
      payloadMbps: Double(byteCount) * 8 / elapsed / 1_000_000,
      encodeMedianMillis: frameCount > 0 ? VideoStatistics.median(samples) : nil))
  }
}

/// One HEVC encoder per stream. Reconfiguration of bitrate reuses the session.
final class VideoEncoder {
  private var session: VTCompressionSession?
  private let width: Int
  private let height: Int
  private var profile: (fps: Int, bitrate: Int)
  private let send: (Data, Bool, Int64) -> Void
  private let onEncoded: (Double, Int) -> Void
  private var frameIndex: Int64 = 0

  init(
    width: Int, height: Int, profile: (fps: Int, bitrate: Int),
    send: @escaping (Data, Bool, Int64) -> Void,
    onEncoded: @escaping (Double, Int) -> Void
  ) {
    self.width = width
    self.height = height
    self.profile = profile
    self.send = send
    self.onEncoded = onEncoded
    createSession()
  }

  var pixelSize: (width: Int, height: Int) { (width, height) }

  func update(profile: (fps: Int, bitrate: Int)) -> Bool {
    guard let session else { return false }
    let bitrateStatus = VTSessionSetProperty(
      session, key: kVTCompressionPropertyKey_AverageBitRate,
      value: profile.bitrate as CFNumber)
    guard bitrateStatus == noErr else { return false }
    self.profile = profile
    return true
  }

  func encode(_ buffer: CVPixelBuffer, pts: CMTime) {
    guard let session else { return }
    let started = VideoStatistics.now()
    frameIndex += 1
    let duration = CMTime(value: 1, timescale: CMTimeScale(profile.fps))
    let status = VTCompressionSessionEncodeFrame(
      session, imageBuffer: buffer, presentationTimeStamp: pts, duration: duration,
      frameProperties: nil, infoFlagsOut: nil
    ) { [weak self] status, flags, sample in
      guard let self, status == noErr, let sample else { return }
      _ = flags
      let millis = VideoStatistics.seconds(from: started, to: VideoStatistics.now()) * 1000
      guard let data = HEVCBitstream.annexB(sample), !data.isEmpty else { return }
      let keyframe = HEVCBitstream.picture(data).keyframe
      let micros = Int64(Date().timeIntervalSince1970 * 1_000_000)
      self.onEncoded(millis, data.count)
      self.send(data, keyframe, micros)
    }
    if status != noErr {
      // A dropped encode is recovered by the next keyframe one second later.
    }
  }

  func invalidate() {
    if let session {
      VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
      VTCompressionSessionInvalidate(session)
    }
    session = nil
  }

  private func createSession() {
    var session: VTCompressionSession?
    let specification: [CFString: Any] = [
      kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true,
      kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: false,
    ]
    let attributes: [CFString: Any] = [
      kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
      kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
      kCVPixelBufferMetalCompatibilityKey: true,
    ]
    let status = VTCompressionSessionCreate(
      allocator: kCFAllocatorDefault, width: Int32(width), height: Int32(height),
      codecType: kCMVideoCodecType_HEVC,
      encoderSpecification: specification as CFDictionary,
      imageBufferAttributes: attributes as CFDictionary, compressedDataAllocator: nil,
      outputCallback: nil, refcon: nil, compressionSessionOut: &session)
    guard status == noErr, let session else { return }
    set(session, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
    set(session, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
    set(session, kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_HEVC_Main_AutoLevel)
    set(session, kVTCompressionPropertyKey_ExpectedFrameRate, profile.fps as CFNumber)
    set(session, kVTCompressionPropertyKey_MaxKeyFrameInterval, profile.fps as CFNumber)
    set(session, kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, 1 as CFNumber)
    set(session, kVTCompressionPropertyKey_AverageBitRate, profile.bitrate as CFNumber)
    VTCompressionSessionPrepareToEncodeFrames(session)
    self.session = session
  }

  private func set(_ session: VTCompressionSession, _ key: CFString, _ value: CFTypeRef?) {
    VTSessionSetProperty(session, key: key, value: value)
  }
}
