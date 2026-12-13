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

/// Captures one window with ScreenCaptureKit and encodes HEVC with VideoToolbox.
/// The stream starts only after the source explicitly allowed the window and
/// stops as soon as the grant disappears.
final class WindowStreamer: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
  private let window: SCWindow
  private let quality: VideoQuality
  private let send: (Data, Bool, Int64) -> Void
  private let failed: (String) -> Void
  private let onStats: (VideoMetrics) -> Void

  private var stream: SCStream?
  private var configuration: SCStreamConfiguration?
  private var encoder: VideoEncoder?
  private let sampleQueue = DispatchQueue(label: "dev.oriel.capture")
  private let lock = NSLock()
  private var frames: UInt64 = 0
  private var bytes: UInt64 = 0
  private var pendingFrames: UInt64 = 0
  private var pendingBytes: UInt64 = 0
  private var encodeMillis: [Double] = []
  private var startedAt = Date()
  private var statsTimer: Timer?
  private var stopped = false
  private(set) var profile: (fps: Int, bitrate: Int)

  init(
    window: SCWindow, quality: VideoQuality,
    send: @escaping (Data, Bool, Int64) -> Void,
    failed: @escaping (String) -> Void,
    onStats: @escaping (VideoMetrics) -> Void
  ) {
    self.window = window
    self.quality = quality
    self.send = send
    self.failed = failed
    self.onStats = onStats
    self.profile = quality.profile(active: NSApplication.shared.isActive)
    super.init()
  }

  func start() async throws {
    let scale = NSScreen.main?.backingScaleFactor ?? 2
    let width = min(2560, max(320, Int(window.frame.width * scale)))
    let height = min(1600, max(200, Int(window.frame.height * scale)))
    let configuration = SCStreamConfiguration()
    configuration.width = width
    configuration.height = height
    configuration.pixelFormat = kCVPixelFormatType_32BGRA
    configuration.colorSpaceName = CGColorSpace.sRGB
    configuration.minimumFrameInterval = CMTime(
      value: 1, timescale: CMTimeScale(profile.fps))
    configuration.queueDepth = 3
    configuration.showsCursor = false
    configuration.ignoreShadowsSingleWindow = true
    configuration.scalesToFit = true
    configuration.preservesAspectRatio = true
    configuration.capturesAudio = false
    if #available(macOS 14.2, *) { configuration.includeChildWindows = false }
    let filter = SCContentFilter(desktopIndependentWindow: window)
    let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
    try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
    try await stream.startCapture()
    self.stream = stream
    self.configuration = configuration
    DispatchQueue.main.async { [weak self] in self?.startTimer() }
  }

  func stop() {
    stopped = true
    statsTimer?.invalidate()
    statsTimer = nil
    if let stream {
      stream.stopCapture { _ in }
    }
    stream = nil
    encoder?.invalidate()
    encoder = nil
  }

  func updateQuality(_ quality: VideoQuality) {
    let next = quality.profile(active: NSApplication.shared.isActive)
    encoder?.update(bitrate: next.bitrate)
    guard next.fps != profile.fps else {
      profile = next
      return
    }
    profile = next
    applyFrameRate(next.fps)
  }

  func applicationActivationChanged(active: Bool) {
    guard quality == .auto else { return }
    let next = quality.profile(active: active)
    if next.fps != profile.fps {
      profile = next
      applyFrameRate(next.fps)
    }
    encoder?.update(bitrate: next.bitrate)
  }

  private func applyFrameRate(_ fps: Int) {
    guard let stream, let configuration else { return }
    configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
    Task { try? await stream.updateConfiguration(configuration) }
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
    }
    encoder?.encode(buffer, pts: CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
  }

  func stream(_ stream: SCStream, didStopWithError error: Error) {
    guard !stopped else { return }
    stopped = true
    failed("窗口画面已结束 · \(error.localizedDescription)")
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
    startedAt = Date()
    statsTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
      self?.publish()
    }
  }

  private func publish() {
    lock.lock()
    let frameCount = pendingFrames
    let byteCount = pendingBytes
    pendingFrames = 0
    pendingBytes = 0
    frames += frameCount
    bytes += byteCount
    let samples = encodeMillis
    lock.unlock()
    let elapsed = max(0.001, Date().timeIntervalSince(startedAt))
    var metrics = VideoMetrics()
    metrics.frames = frames
    metrics.fps = Double(frameCount) / elapsed
    metrics.bitrate = Double(byteCount) * 8 / elapsed / 1_000_000
    metrics.decodeMillis = VideoStatistics.percentile(samples, 0.5)
    onStats(metrics)
    startedAt = Date()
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

  func update(bitrate: Int) {
    profile.bitrate = bitrate
    guard let session else { return }
    var value = bitrate
    VTSessionSetProperty(
      session, key: kVTCompressionPropertyKey_AverageBitRate,
      value: CFNumberCreate(kCFAllocatorDefault, .sInt64Type, &value))
  }

  func encode(_ buffer: CVPixelBuffer, pts: CMTime) {
    guard let session else { return }
    let started = Date()
    frameIndex += 1
    let duration = CMTime(value: 1, timescale: CMTimeScale(profile.fps))
    let status = VTCompressionSessionEncodeFrame(
      session, imageBuffer: buffer, presentationTimeStamp: pts, duration: duration,
      frameProperties: nil, infoFlagsOut: nil
    ) { [weak self] status, flags, sample in
      guard let self, status == noErr, let sample else { return }
      _ = flags
      let millis = Date().timeIntervalSince(started) * 1000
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
