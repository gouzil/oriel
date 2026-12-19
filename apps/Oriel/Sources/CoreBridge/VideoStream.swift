import AVFoundation
import CoreMedia
import Foundation
import VideoToolbox

/// HEVC bitstream helpers. Pictures cross the wire as Annex B so the sender can
/// carry VPS/SPS/PPS with every keyframe; VideoToolbox consumes length-prefixed
/// samples, so the receiver converts back.
enum HEVCBitstream {
  static let vps: UInt8 = 32
  static let sps: UInt8 = 33
  static let pps: UInt8 = 34

  struct Picture {
    var parameterSets: [Data] = []
    var nals: [Data] = []
    var keyframe = false
  }

  static func nalUnits(_ data: Data) -> [Data] {
    let bytes = [UInt8](data)
    var starts: [Int] = []
    var index = 0
    while index + 3 <= bytes.count {
      if bytes[index] == 0, bytes[index + 1] == 0, bytes[index + 2] == 1 {
        starts.append(index + 3)
        index += 3
      } else {
        index += 1
      }
    }
    var units: [Data] = []
    for (position, start) in starts.enumerated() {
      let end = position + 1 < starts.count ? starts[position + 1] - 3 : bytes.count
      guard end > start else { continue }
      var unit = Data(bytes[start..<end])
      while unit.last == 0 { unit.removeLast() }
      if !unit.isEmpty { units.append(unit) }
    }
    return units
  }

  static func picture(_ data: Data) -> Picture {
    var picture = Picture()
    for unit in nalUnits(data) {
      guard unit.count >= 2, let first = unit.first else { continue }
      let kind = (first >> 1) & 0x3F
      switch kind {
      case vps, sps, pps: picture.parameterSets.append(unit)
      default:
        picture.nals.append(unit)
        if (16...23).contains(kind) { picture.keyframe = true }
      }
    }
    return picture
  }

  static func lengthPrefixed(_ nals: [Data]) -> Data {
    var out = Data()
    for nal in nals {
      var length = UInt32(nal.count).bigEndian
      withUnsafeBytes(of: &length) { out.append(contentsOf: $0) }
      out.append(nal)
    }
    return out
  }

  static func annexB(_ sample: CMSampleBuffer) -> Data? {
    guard let format = CMSampleBufferGetFormatDescription(sample) else { return nil }
    var out = Data()
    var count = 0
    if CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
      format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
      parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil) == noErr
    {
      for index in 0..<count {
        var pointer: UnsafePointer<UInt8>?
        var size = 0
        guard
          CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
            format, parameterSetIndex: index, parameterSetPointerOut: &pointer,
            parameterSetSizeOut: &size, parameterSetCountOut: nil,
            nalUnitHeaderLengthOut: nil) == noErr, let pointer
        else { continue }
        out.append(contentsOf: [0, 0, 0, 1])
        out.append(pointer, count: size)
      }
    }
    guard let block = CMSampleBufferGetDataBuffer(sample) else { return out.isEmpty ? nil : out }
    var length = 0
    var pointer: UnsafeMutablePointer<Int8>?
    guard
      CMBlockBufferGetDataPointer(
        block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length,
        dataPointerOut: &pointer) == noErr, let pointer
    else { return out.isEmpty ? nil : out }
    var offset = 0
    let bytes = UnsafeRawPointer(pointer).assumingMemoryBound(to: UInt8.self)
    while offset + 4 <= length {
      let size =
        Int(bytes[offset]) << 24 | Int(bytes[offset + 1]) << 16 | Int(bytes[offset + 2]) << 8
        | Int(bytes[offset + 3])
      offset += 4
      guard size > 0, offset + size <= length else { break }
      out.append(contentsOf: [0, 0, 0, 1])
      out.append(bytes + offset, count: size)
      offset += size
    }
    return out.isEmpty ? nil : out
  }

  static func formatDescription(_ sets: [Data]) -> CMVideoFormatDescription? {
    guard sets.count >= 2 else { return nil }
    var pointers: [UnsafePointer<UInt8>] = []
    var sizes: [Int] = []
    var allocations: [UnsafeMutablePointer<UInt8>] = []
    defer { allocations.forEach { $0.deallocate() } }
    for set in sets {
      let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: set.count)
      set.copyBytes(to: buffer, count: set.count)
      allocations.append(buffer)
      pointers.append(UnsafePointer(buffer))
      sizes.append(set.count)
    }
    var format: CMVideoFormatDescription?
    let status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
      allocator: kCFAllocatorDefault, parameterSetCount: pointers.count,
      parameterSetPointers: pointers, parameterSetSizes: sizes, nalUnitHeaderLength: 4,
      extensions: nil,
      formatDescriptionOut: &format)
    return status == noErr ? format : nil
  }
}

/// Session lifecycle and frame submission run on the main queue, as does
/// final presentation. VideoToolbox callbacks may update recovery state
/// from another thread; never hold the state lock across VT or the sink.
final class VideoDecoder {
  private let lock = NSLock()
  private var session: VTDecompressionSession?
  private var format: CMVideoFormatDescription?
  private var generation: UInt64 = 0
  private var nextSubmission: UInt64 = 0
  private var latestFailure: UInt64 = 0
  private var latestDecodedKey: UInt64 = 0
  var onFrame: ((CVImageBuffer, CMTime, ReceivedFrame, UInt64) -> Void)?

  func decode(_ frame: ReceivedFrame) {
    dispatchPrecondition(condition: .onQueue(.main))
    let picture = HEVCBitstream.picture(frame.bytes)
    let next = HEVCBitstream.formatDescription(picture.parameterSets)
    let (initialGeneration, changed) = lock.withLock {
      (generation, next.map { next in format.map { CFEqual($0, next) } != true } ?? false)
    }
    if changed, let next {
      let replacement = makeSession(next)
      let (installed, oldSession) = lock.withLock { () -> (Bool, VTDecompressionSession?) in
        guard generation == initialGeneration else { return (false, nil) }
        let oldSession = session
        session = replacement
        format = next
        advanceGeneration()
        return (true, oldSession)
      }
      if let oldSession { VTDecompressionSessionInvalidate(oldSession) }
      if !installed {
        if let replacement { VTDecompressionSessionInvalidate(replacement) }
        return
      }
    }
    guard !picture.nals.isEmpty else { return }
    let expectedGeneration = changed ? initialGeneration &+ 1 : initialGeneration
    guard let (format, session, ordinal) = lock.withLock({ () -> (CMVideoFormatDescription, VTDecompressionSession, UInt64)? in
      guard generation == expectedGeneration, let format, let session,
            picture.keyframe || latestFailure <= latestDecodedKey else { return nil }
      nextSubmission += 1
      return (format, session, nextSubmission)
    }) else { return }
    var block: CMBlockBuffer?
    let payload = HEVCBitstream.lengthPrefixed(picture.nals)
    guard
      CMBlockBufferCreateWithMemoryBlock(
        allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: payload.count,
        blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
        dataLength: payload.count, flags: 0, blockBufferOut: &block) == noErr, let block
    else { return }
    let copied = payload.withUnsafeBytes { raw in
      CMBlockBufferReplaceDataBytes(
        with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0,
        dataLength: payload.count)
    }
    guard copied == noErr else { return }
    var timing = CMSampleTimingInfo(
      duration: .invalid,
      presentationTimeStamp: CMTime(value: Int64(frame.sequence), timescale: 60),
      decodeTimeStamp: .invalid)
    var sample: CMSampleBuffer?
    guard
      CMSampleBufferCreateReady(
        allocator: kCFAllocatorDefault, dataBuffer: block,
        formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 1,
        sampleTimingArray: &timing, sampleSizeEntryCount: 0, sampleSizeArray: nil,
        sampleBufferOut: &sample) == noErr, let sample
    else { return }
    let keyframe = picture.keyframe
    #if ORIEL_DECODER_CHECKS
    let submit = decodeFrameForChecks
    #else
    let submit: (
      VTDecompressionSession, CMSampleBuffer, VTDecodeFrameFlags,
      UnsafeMutablePointer<VTDecodeInfoFlags>?,
      @escaping (OSStatus, VTDecodeInfoFlags, CVImageBuffer?, CMTime, CMTime) -> Void
    ) -> OSStatus = { session, sample, flags, info, callback in
      VTDecompressionSessionDecodeFrame(
        session, sampleBuffer: sample, flags: flags, infoFlagsOut: info, outputHandler: callback)
    }
    #endif
    let status = submit(
      session, sample, [._EnableAsynchronousDecompression], nil
    ) { [weak self] status, _, image, pts, _ in
      guard let self else { return }
      guard status == noErr, let image else {
        if status != noErr { self.noteFailure(generation: expectedGeneration, ordinal: ordinal) }
        return
      }
      let current = self.lock.withLock {
        guard self.generation == expectedGeneration else { return false }
        if keyframe { self.latestDecodedKey = max(self.latestDecodedKey, ordinal) }
        return true
      }
      if current { self.onFrame?(image, pts, frame, expectedGeneration) }
    }
    if status != noErr { noteFailure(generation: expectedGeneration, ordinal: ordinal) }
  }

  private func noteFailure(generation expected: UInt64, ordinal: UInt64) {
    lock.withLock {
      guard generation == expected else { return }
      latestFailure = max(latestFailure, ordinal)
    }
  }

  // Caller holds lock.
  private func advanceGeneration() {
    generation &+= 1
    nextSubmission = 0
    latestFailure = 0
    latestDecodedKey = 0
  }

  // The caller must commit the sample in the same main-queue turn.
  func canPresent(_ epoch: UInt64) -> Bool {
    dispatchPrecondition(condition: .onQueue(.main))
    return lock.withLock { generation == epoch }
  }

  func invalidate() {
    dispatchPrecondition(condition: .onQueue(.main))
    let oldSession = lock.withLock {
      let oldSession = session
      session = nil
      format = nil
      advanceGeneration()
      return oldSession
    }
    if let oldSession { VTDecompressionSessionInvalidate(oldSession) }
  }

  private func makeSession(_ format: CMVideoFormatDescription) -> VTDecompressionSession? {
    var session: VTDecompressionSession?
    let specification: [CFString: Any] = [
      kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true
    ]
    let attributes: [CFString: Any] = [
      kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
      kCVPixelBufferMetalCompatibilityKey: true,
    ]
    let status = VTDecompressionSessionCreate(
      allocator: kCFAllocatorDefault, formatDescription: format,
      decoderSpecification: specification as CFDictionary,
      imageBufferAttributes: attributes as CFDictionary,
      outputCallback: nil, decompressionSessionOut: &session)
    return status == noErr ? session : nil
  }
}

/// Bridges the Rust callback into Swift. `handler` runs on the datagram reader
/// thread, never on the main thread.
final class FrameReceiver: FrameSink, @unchecked Sendable {
  private let handler: (ReceivedFrame) -> Void

  init(_ handler: @escaping (ReceivedFrame) -> Void) {
    self.handler = handler
  }

  func onFrame(frame: ReceivedFrame) { handler(frame) }
}
