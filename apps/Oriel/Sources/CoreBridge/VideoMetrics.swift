import Dispatch
import Foundation

enum VideoStatistics {
  static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

  static func seconds(from start: UInt64, to end: UInt64) -> Double {
    end >= start ? Double(end - start) / 1_000_000_000 : 0
  }

  static func median(_ samples: [Double]) -> Double? {
    let ordered = samples.sorted()
    guard !ordered.isEmpty else { return nil }
    let middle = ordered.count / 2
    if ordered.count.isMultiple(of: 2) {
      return (ordered[middle - 1] + ordered[middle]) / 2
    }
    return ordered[middle]
  }
}

/// A metric is labelled by its measuring endpoint, not shared wire timestamps.
enum VideoMetrics: Equatable {
  case source(encodedFPS: Double, payloadMbps: Double, encodeMedianMillis: Double?)
  case receiver(enqueuedFPS: Double?, firstEnqueueMillis: Double, afterReconnect: Bool = false)

  var summary: String {
    let parts: [String]
    switch self {
    case let .source(fps, mbps, median):
      parts = [String(format: "编码 %.0f fps", fps),
               String(format: "编码载荷 %.1f Mbps", mbps)]
        + (median.map { [String(format: "编码 p50 %.0f ms", $0)] } ?? [])
    case let .receiver(fps, firstEnqueueMillis, afterReconnect):
      let start = afterReconnect ? "重连请求" : "点选"
      parts = (fps.map { [String(format: "入队 %.0f fps", $0)] } ?? [])
        + [String(format: "\(start)至首帧入队 %.0f ms", firstEnqueueMillis)]
    }
    return parts.joined(separator: " · ")
  }
}

/// Owned by one viewer. Only a frame accepted by that viewer's current
/// presentation gate can be counted, and this does not prove it reached pixels.
struct ViewerVideoMeasurements {
  let selectedAt: UInt64
  private let afterReconnect: Bool
  private var firstEnqueueMillis: Double?
  private var sampleAt: UInt64?
  private var sampledFPS: Double?
  private var enqueued = 0

  init(selectedAt: UInt64, afterReconnect: Bool = false) {
    self.selectedAt = selectedAt
    self.afterReconnect = afterReconnect
  }

  @discardableResult
  mutating func recordEnqueue(at now: UInt64) -> Bool {
    guard firstEnqueueMillis == nil else {
      enqueued += 1
      return false
    }
    firstEnqueueMillis = VideoStatistics.seconds(from: selectedAt, to: now) * 1000
    sampleAt = now
    return true
  }

  mutating func snapshot(at now: UInt64) -> VideoMetrics? {
    guard let firstEnqueueMillis, let sampleAt else { return nil }
    let elapsed = VideoStatistics.seconds(from: sampleAt, to: now)
    if elapsed >= 0.5 {
      sampledFPS = Double(enqueued) / elapsed
      self.sampleAt = now
      enqueued = 0
    }
    return .receiver(
      enqueuedFPS: sampledFPS, firstEnqueueMillis: firstEnqueueMillis,
      afterReconnect: afterReconnect)
  }
}
