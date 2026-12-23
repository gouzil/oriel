import Foundation

/// Bounds concurrent capture/encoder work on one Mac and steps quality down
/// before the machine reaches its hardware-encoder limit.
struct VideoStreamQuota {
  let maxStreams: Int

  init(maxStreams: Int) {
    self.maxStreams = max(1, maxStreams)
  }

  init(physicalMemory: UInt64) {
    let gib = 1 << 30
    if physicalMemory >= 16 * gib {
      maxStreams = 12
    } else if physicalMemory >= 8 * gib {
      maxStreams = 8
    } else {
      maxStreams = 4
    }
  }

  static var device: VideoStreamQuota {
    VideoStreamQuota(physicalMemory: ProcessInfo.processInfo.physicalMemory)
  }

  func canAdd(active: Int) -> Bool {
    active < maxStreams
  }

  func effectiveQuality(requested: VideoQuality, active: Int) -> VideoQuality {
    guard active > 2 else { return requested }
    if active <= 5 {
      return requested == .still ? .still : .balanced
    }
    return .still
  }
}
