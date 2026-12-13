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
      guard let first = unit.first else { continue }
      switch first & 0x1F {
      case vps, sps, pps: picture.parameterSets.append(unit)
      default:
        picture.nals.append(unit)
        if (16...23).contains(first & 0x1F) || (32...34).contains(first & 0x1F) {
          picture.keyframe = true
        }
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

/// Decodes received pictures and reports decode-complete timing. Only the Rust
/// datagram reader thread calls `decode`, so the session needs no lock.
final class VideoDecoder {
  private var session: VTDecompressionSession?
  private var format: CMVideoFormatDescription?
  private var failed = false
  var onFrame: ((CVImageBuffer, CMTime, ReceivedFrame) -> Void)?

  func decode(_ frame: ReceivedFrame) {
    let picture = HEVCBitstream.picture(frame.bytes)
    if let next = HEVCBitstream.formatDescription(picture.parameterSets),
      format.map({ CFEqual($0, next) }) != true
    {
      format = next
      session = makeSession(next)
      failed = false
    }
    guard let format, let session, !picture.nals.isEmpty else { return }
    if failed && !picture.keyframe { return }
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
    let status = VTDecompressionSessionDecodeFrame(
      session, sampleBuffer: sample, flags: [._EnableAsynchronousDecompression],
      infoFlagsOut: nil
    ) { [weak self] status, _, image, pts, _ in
      guard status == noErr, let image else {
        if status != noErr { self?.failed = true }
        return
      }
      self?.onFrame?(image, pts, frame)
    }
    if status != noErr { failed = true }
  }

  func invalidate() {
    if let session { VTDecompressionSessionInvalidate(session) }
    session = nil
    format = nil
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

enum VideoStatistics {
  static func percentile(_ samples: [Double], _ fraction: Double) -> Double {
    guard !samples.isEmpty else { return 0 }
    let sorted = samples.sorted()
    let index = min(sorted.count - 1, max(0, Int((Double(sorted.count - 1) * fraction).rounded())))
    return sorted[index]
  }
}

struct VideoMetrics: Equatable {
  var frames: UInt64 = 0
  var datagrams: UInt64 = 0
  var incomplete: UInt64 = 0
  var missing: UInt64 = 0
  var firstFrameMillis: Double = 0
  var networkMillis: Double = 0
  var decodeMillis: Double = 0
  var fps: Double = 0
  var bitrate: Double = 0

  var summary: String {
    guard frames > 0 else { return "等待画面" }
    let lost = incomplete + missing
    return String(
      format: "%.0f fps · %.1f Mbps · 网络 %.0f ms · 解码 %.0f ms · 丢帧 %llu",
      fps, bitrate, networkMillis, decodeMillis, lost)
  }
}
