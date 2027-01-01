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

  var appliedStatus: String {
    "已设置采集上限 \(fps) fps · 编码目标 \(bitrate / 1_000_000) Mbps"
  }
}

/// Captures one window with ScreenCaptureKit and encodes HEVC with VideoToolbox.
/// The stream starts only after the source explicitly allowed the window and
/// stops as soon as the grant disappears.
final class WindowStreamer: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
  private let window: SCWindow
  private let ownerPID: pid_t?
  private var quality: VideoQuality
  private var qualityQueue = VideoQualityQueue<QualityTarget>()
  private var qualityTask: Task<Void, Never>?
  private let onQualityStatus: (String) -> Void
  private let onGeometry: (SourceVideoGeometry) -> Void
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
  @MainActor private(set) var geometryStartMicros = CaptureGeometry.hostMicros()
  // sampleQueue owns this copy while the main actor observes window changes.
  private var expectedPixels: CGSize?
  private var expectedSize: CGSize
  private var captureSize: CGSize
  // SCStream, the pending start, timers and configuration updates are
  // main-actor owned.
  private var cancelled = false
  private var configurationTask: Task<Bool, Never>?
  private var configurationGeneration: UInt64 = 0
  private var configuredBackingScale: CGFloat?
  private var ownerIsActive: Bool {
    AutoQualityPolicy.ownerIsActive(
      frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier,
      ownerPID: ownerPID)
  }

  init(
    window: SCWindow, quality: VideoQuality,
    send: @escaping (Data, Bool, Int64) -> Void,
    failed: @escaping (String) -> Void,
    onStats: @escaping (VideoMetrics) -> Void,
    onQualityStatus: @escaping (String) -> Void,
    onGeometry: @escaping (SourceVideoGeometry) -> Void = { _ in }
  ) {
    self.window = window
    let ownerPID = window.owningApplication?.processID
    self.ownerPID = ownerPID
    self.quality = quality
    self.send = send
    self.failed = failed
    self.onStats = onStats
    self.onQualityStatus = onQualityStatus
    self.onGeometry = onGeometry
    self.profile = quality.profile(active: AutoQualityPolicy.ownerIsActive(
      frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier,
      ownerPID: ownerPID))
    self.expectedSize = window.frame.size
    self.captureSize = window.frame.size
    super.init()
  }

  @MainActor func start() async throws {
    guard #available(macOS 14.2, *) else { throw SharingError.unavailable }
    guard !cancelled else { throw CancellationError() }
    let initial = sampleQueue.sync { profile }
    // WindowSource resolved this frame against the live window before startup.
    let configuration = makeConfiguration(fps: initial.fps, resolvedFrame: window.frame)
    let filter = SCContentFilter(desktopIndependentWindow: window)
    let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
    let encoder = VideoEncoder(
      width: configuration.width, height: configuration.height, profile: initial, send: send,
      onEncoded: { [weak self] millis, byteCount in self?.record(millis, byteCount) })
    guard encoder.isAvailable else { throw SharingError.encoderUnavailable }
    sampleQueue.sync {
      self.expectedPixels = CGSize(width: configuration.width, height: configuration.height)
      self.encoder = encoder
    }
    do {
      try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
      try await stream.startCapture()
    } catch {
      sampleQueue.async { [self] in
        self.encoder?.invalidate()
        self.encoder = nil
      }
      throw error
    }
    guard !cancelled, !Task.isCancelled else {
      try? await stream.stopCapture()
      sampleQueue.async { [self] in
        self.encoder?.invalidate()
        self.encoder = nil
      }
      throw CancellationError()
    }
    self.stream = stream
    startTimer()
    let desired = quality.profile(active: ownerIsActive)
    if QualityTarget(desired) == QualityTarget(initial) {
      qualityQueue.cancel()
      onQualityStatus(QualityTarget(initial).appliedStatus)
    } else {
      enqueueQuality(for: desired)
    }
  }

  @MainActor func stop() {
    guard !cancelled else { return }
    cancelled = true
    qualityQueue.cancel()
    qualityTask?.cancel()
    qualityTask = nil
    statsTimer?.invalidate()
    statsTimer = nil
    configurationTask?.cancel()
    configurationTask = nil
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
    enqueueQuality(for: quality.profile(active: ownerIsActive))
  }

  @MainActor func frontmostApplicationChanged() {
    guard quality == .auto else { return }
    enqueueQuality(for: quality.profile(active: ownerIsActive))
  }

  /// Current logical window size in points and the source screen backing scale.
  @MainActor func currentGeometry() -> SourceVideoGeometry {
    let scale =
      configuredBackingScale ?? CaptureGeometry.backingScale(for: liveWindowFrame() ?? window.frame)
    return SourceVideoGeometry(
      windowWidth: Double(captureSize.width), windowHeight: Double(captureSize.height),
      backingScale: Double(scale))
  }

  @MainActor func windowDidResize(width: Double, height: Double) {
    guard width.isFinite, height.isFinite, width > 0, height > 0, !cancelled else { return }
    let size = CGSize(width: width, height: height)
    guard abs(size.width - captureSize.width) >= 1 || abs(size.height - captureSize.height) >= 1
    else { return }
    geometryStartMicros = CaptureGeometry.hostMicros()
    captureSize = size
    sampleQueue.async { [self] in
      expectedSize = size
      encoder?.invalidate()
      encoder = nil
    }
    scheduleResizeConfiguration()
  }

  /// Queues a configuration update behind any in-flight quality update so
  /// ScreenCaptureKit never receives concurrent updates.
  @MainActor private func scheduleResizeConfiguration() {
    guard stream != nil else { return }
    geometryStartMicros = CaptureGeometry.hostMicros()
    configurationGeneration &+= 1
    let generation = configurationGeneration
    let previous = configurationTask
    let task = Task { [weak self] () -> Bool in
      if let previous { _ = await previous.value }
      guard let self, !self.cancelled, !Task.isCancelled, let stream = self.stream,
            generation == self.configurationGeneration
      else { return false }
      let fps = self.sampleQueue.sync { self.profile.fps }
      let configuration = self.makeConfiguration(fps: fps)
      self.geometryStartMicros = CaptureGeometry.hostMicros()
      let pixels = CGSize(width: configuration.width, height: configuration.height)
      self.sampleQueue.sync { self.expectedPixels = pixels }
      guard (try? await stream.updateConfiguration(configuration)) != nil else { return false }
      self.onGeometry(self.currentGeometry())
      return true
    }
    configurationTask = task
  }

  @MainActor private func enqueueQuality(for profile: (fps: Int, bitrate: Int)) {
    guard !cancelled else { return }
    qualityQueue.select(QualityTarget(profile))
    onQualityStatus("正在应用档位…")
    applyNextQuality()
  }

  @MainActor private func applyNextQuality() {
    guard !cancelled, qualityTask == nil, let stream,
          let request = qualityQueue.next()
    else { return }
    qualityTask = Task { [weak self] in
      guard let self else { return }
      let target = request.value
      let previous = self.configurationTask
      let update = Task { [weak self] () -> Bool in
        if let previous { _ = await previous.value }
        guard let self, !self.cancelled, !Task.isCancelled, self.stream === stream
        else { return false }
        let configuration = self.makeConfiguration(fps: target.fps)
        guard (try? await stream.updateConfiguration(configuration)) != nil,
              !self.cancelled, !Task.isCancelled, self.stream === stream
        else { return false }
        return self.sampleQueue.sync {
          let profile = (fps: target.fps, bitrate: target.bitrate)
          guard let encoder = self.encoder else {
            self.profile = profile
            return true
          }
          guard encoder.update(profile: profile) else { return false }
          self.profile = profile
          return true
        }
      }
      self.configurationTask = update
      let applied = await update.value
      guard !self.cancelled, !Task.isCancelled, self.stream === stream else { return }
      let latest = self.qualityQueue.complete(request)
      self.qualityTask = nil
      if latest {
        self.onQualityStatus(applied
          ? target.appliedStatus
          : "档位未完全应用，实际参数可能仍为上一档")
      }
      self.applyNextQuality()
    }
  }

  @MainActor private func makeConfiguration(
    fps: Int, resolvedFrame: CGRect? = nil
  ) -> SCStreamConfiguration {
    let frame = resolvedFrame ?? liveWindowFrame() ?? window.frame
    let scale = CaptureGeometry.backingScale(for: frame)
    configuredBackingScale = scale
    let pixels = CaptureGeometry.pixelSize(windowPoints: captureSize, backingScale: scale)
      ?? (width: Int(CaptureGeometry.minPixels.width),
          height: Int(CaptureGeometry.minPixels.height))
    let configuration = SCStreamConfiguration()
    configuration.width = pixels.width
    configuration.height = pixels.height
    configuration.pixelFormat = kCVPixelFormatType_32BGRA
    configuration.colorSpaceName = CGColorSpace.sRGB
    configuration.minimumFrameInterval = CMTime(
      value: 1, timescale: CMTimeScale(fps))
    configuration.queueDepth = 3
    configuration.showsCursor = false
    configuration.ignoreShadowsSingleWindow = true
    configuration.scalesToFit = true
    // The viewer already aspect-fits the video. Avoid a second inset during resize.
    configuration.preservesAspectRatio = false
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
    let width = CVPixelBufferGetWidth(buffer)
    let height = CVPixelBufferGetHeight(buffer)
    if let current = encoder,
       current.pixelSize.width != width || current.pixelSize.height != height {
      current.invalidate()
      encoder = nil
    }
    if encoder == nil {
      let created = VideoEncoder(
        width: width, height: height,
        profile: profile, send: send,
        onEncoded: { [weak self] millis, byteCount in self?.record(millis, byteCount) })
      guard created.isAvailable else {
        stopped = true
        failed(SharingError.encoderUnavailable.localizedDescription)
        return
      }
      encoder = created
      DispatchQueue.main.async { [weak self] in self?.applyNextQuality() }
    }
    // Keep video flowing during reconfiguration, but mark mismatched pictures
    // as predating the resize even if VT completes them after the new frame.
    let screen = (attachments.first?[.screenRect] as? NSDictionary).flatMap {
      CGRect(dictionaryRepresentation: $0)
    }
    let content = (attachments.first?[.contentRect] as? NSDictionary).flatMap {
      CGRect(dictionaryRepresentation: $0)
    }
    let pixels = CGSize(width: width, height: height)
    let stamp = CaptureGeometry.pictureStamp(
      displayTime: pixels == expectedPixels ? attachments.first?[.displayTime] as? UInt64 : nil,
      screen: screen, content: content, expected: expectedSize,
      contentScale: attachments.first?[.contentScale] as? CGFloat)
    encoder?.encode(buffer, pts: CMSampleBufferGetPresentationTimeStamp(sampleBuffer),
                    pictureMicros: stamp)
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

  @MainActor private func startTimer() {
    statsTimer?.invalidate()
    lock.withLock {
      pendingFrames = 0
      pendingBytes = 0
      encodeMillis.removeAll(keepingCapacity: true)
    }
    startedAt = VideoStatistics.now()
    // The shared timer publishes stats and also notices external resizes and
    // backing-scale changes.
    let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.observeWindowFrame()
        self.publish()
      }
    }
    RunLoop.main.add(timer, forMode: .common)
    statsTimer = timer
  }

  @MainActor private func liveWindowFrame() -> CGRect? {
    guard
      let rows = CGWindowListCopyWindowInfo(.optionIncludingWindow, window.windowID)
        as? [[String: Any]],
      let row = rows.first(where: {
        ($0[kCGWindowNumber as String] as? CGWindowID) == window.windowID
      }),
      let bounds = row[kCGWindowBounds as String] as? NSDictionary,
      let frame = CGRect(dictionaryRepresentation: bounds),
      frame.origin.x.isFinite, frame.origin.y.isFinite,
      frame.width.isFinite, frame.height.isFinite,
      frame.width > 0, frame.height > 0
    else { return nil }
    return frame
  }

  @MainActor private func observeWindowFrame() {
    guard !cancelled, let frame = liveWindowFrame() else { return }
    let size = frame.size
    if abs(size.width - captureSize.width) >= 1 || abs(size.height - captureSize.height) >= 1 {
      windowDidResize(width: Double(size.width), height: Double(size.height))
      return
    }
    let scale = CaptureGeometry.backingScale(for: frame)
    if let configured = configuredBackingScale, abs(scale - configured) > 0.001 {
      configuredBackingScale = scale
      scheduleResizeConfiguration()
    }
  }

  @MainActor private func publish() {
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

  #if ORIEL_ENCODER_BENCHMARK
  struct BenchmarkOutput {
    let submitted: CMTime
    let returned: CMTime?
    let status: OSStatus
    let flags: VTEncodeInfoFlags
    let millis: Double?
    let completedNS: UInt64
    let hasVCL: Bool
    let keyframe: Bool
    let payloadBytes: Int
  }

  var benchmarkOutput: ((BenchmarkOutput) -> Void)?

  var benchmarkSubmitStatus: ((CMTime, OSStatus, VTEncodeInfoFlags) -> Void)?
  private(set) var benchmarkCreateStatus: OSStatus?
  private(set) var benchmarkPrepareStatus: OSStatus?
  private(set) var benchmarkDrainStatus: OSStatus?
  private(set) var benchmarkUpdateStatus: OSStatus?
  private(set) var benchmarkCreateProperties: [(String, OSStatus)] = []

  func benchmarkReadback() -> [String: String] {
    guard let session else { return ["session": "unavailable"] }
    let keys = [
      ("MaxKeyFrameInterval", kVTCompressionPropertyKey_MaxKeyFrameInterval),
      ("MaxKeyFrameIntervalDuration", kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration),
      ("ExpectedFrameRate", kVTCompressionPropertyKey_ExpectedFrameRate),
      ("AverageBitRate", kVTCompressionPropertyKey_AverageBitRate),
      ("hardware", kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder),
    ]
    var snapshot = ["session": "available"]
    for (name, key) in keys {
      var result: Unmanaged<CFTypeRef>?
      let status = VTSessionCopyProperty(session, key: key, allocator: nil, valueOut: &result)
      let value = result?.takeRetainedValue()
      snapshot[name + "_status"] = String(status)
      if status == noErr, let number = value as? NSNumber {
        snapshot[name] = name == "hardware" ? (number.boolValue ? "hardware" : "software") : number.stringValue
      } else {
        snapshot[name] = "unknown"
      }
    }
    return snapshot
  }
  #endif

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
  var isAvailable: Bool { session != nil }

  func update(profile: (fps: Int, bitrate: Int)) -> Bool {
    guard let session else { return false }
    let bitrateStatus = VTSessionSetProperty(
      session, key: kVTCompressionPropertyKey_AverageBitRate,
      value: profile.bitrate as CFNumber)
    #if ORIEL_ENCODER_BENCHMARK
    benchmarkUpdateStatus = bitrateStatus
    #endif
    guard bitrateStatus == noErr else { return false }
    self.profile = profile
    return true
  }

  func encode(_ buffer: CVPixelBuffer, pts: CMTime, pictureMicros: Int64 = 0) {
    guard let session else { return }
    let started = VideoStatistics.now()
    frameIndex += 1
    let duration = CMTime(value: 1, timescale: CMTimeScale(profile.fps))
    let finish: VTCompressionOutputHandler = { [weak self] status, flags, sample in
      #if ORIEL_ENCODER_BENCHMARK
      let completedNS = VideoStatistics.now()
      #endif
      guard let self, status == noErr, let sample else {
        #if ORIEL_ENCODER_BENCHMARK
        self?.benchmarkOutput?(BenchmarkOutput(
          submitted: pts, returned: sample.map(CMSampleBufferGetPresentationTimeStamp),
          status: status, flags: flags, millis: nil, completedNS: completedNS,
          hasVCL: false, keyframe: false, payloadBytes: 0))
        #endif
        return
      }
      _ = flags
      let millis = VideoStatistics.seconds(from: started, to: VideoStatistics.now()) * 1000
      guard let data = HEVCBitstream.annexB(sample), !data.isEmpty else {
        #if ORIEL_ENCODER_BENCHMARK
        self.benchmarkOutput?(BenchmarkOutput(
          submitted: pts, returned: CMSampleBufferGetPresentationTimeStamp(sample),
          status: status, flags: flags, millis: millis, completedNS: completedNS,
          hasVCL: false, keyframe: false, payloadBytes: 0))
        #endif
        return
      }
      let keyframe = HEVCBitstream.picture(data).keyframe
      #if ORIEL_ENCODER_BENCHMARK
      if let benchmarkOutput = self.benchmarkOutput {
        let hasVCL = HEVCBitstream.nalUnits(data).contains {
          guard $0.count >= 2, let first = $0.first else { return false }
          return ((first >> 1) & 0x3f) <= 31
        }
        benchmarkOutput(BenchmarkOutput(
          submitted: pts, returned: CMSampleBufferGetPresentationTimeStamp(sample),
          status: status, flags: flags, millis: millis, completedNS: completedNS,
          hasVCL: hasVCL, keyframe: keyframe, payloadBytes: data.count))
      }
      #endif
      self.onEncoded(millis, data.count)
      self.send(data, keyframe, pictureMicros)
    }
    #if ORIEL_ENCODER_BENCHMARK
    var info = VTEncodeInfoFlags()
    let status = VTCompressionSessionEncodeFrame(
      session, imageBuffer: buffer, presentationTimeStamp: pts, duration: duration,
      frameProperties: nil, infoFlagsOut: &info, outputHandler: finish)
    benchmarkSubmitStatus?(pts, status, info)
    #else
    let status = VTCompressionSessionEncodeFrame(
      session, imageBuffer: buffer, presentationTimeStamp: pts, duration: duration,
      frameProperties: nil, infoFlagsOut: nil, outputHandler: finish)
    #endif
    if status != noErr {
      // A dropped encode is recovered by the next keyframe one second later.
    }
  }

  func invalidate() {
    if let session {
      #if ORIEL_ENCODER_BENCHMARK
      benchmarkDrainStatus = VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
      #else
      VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
      #endif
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
    #if ORIEL_ENCODER_BENCHMARK
    benchmarkCreateStatus = status
    #endif
    guard status == noErr, let session else { return }
    set(session, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
    set(session, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
    set(session, kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_HEVC_Main_AutoLevel)
    set(session, kVTCompressionPropertyKey_ExpectedFrameRate, profile.fps as CFNumber)
    set(session, kVTCompressionPropertyKey_MaxKeyFrameInterval, profile.fps as CFNumber)
    set(session, kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, 1 as CFNumber)
    set(session, kVTCompressionPropertyKey_AverageBitRate, profile.bitrate as CFNumber)
    #if ORIEL_ENCODER_BENCHMARK
    benchmarkPrepareStatus = VTCompressionSessionPrepareToEncodeFrames(session)
    #else
    VTCompressionSessionPrepareToEncodeFrames(session)
    #endif
    self.session = session
  }

  private func set(_ session: VTCompressionSession, _ key: CFString, _ value: CFTypeRef?) {
    #if ORIEL_ENCODER_BENCHMARK
    let status = VTSessionSetProperty(session, key: key, value: value)
    benchmarkCreateProperties.append((key as String, status))
    #else
    VTSessionSetProperty(session, key: key, value: value)
    #endif
  }
}
