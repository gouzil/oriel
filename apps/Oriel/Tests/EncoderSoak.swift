import CoreMedia
import CoreVideo
import Darwin
import Dispatch
import Foundation
import VideoToolbox

private let soakHistogram: [Double] = [2, 5, 10, 16.67, 25, 50, 100, 250, 500, 1000, 2000, 5000]
private let soakBinSeconds = 10
private let soakBinNS: UInt64 = 10_000_000_000
private let productionSoakBins = 180
private let smokeSoakBins = 2
private let soakWarmNS: UInt64 = 2_000_000_000

private struct SoakBin {
  var submitted = 0
  var valid = 0
  var drop = 0
  var miss = 0
  var backpressure = 0
  var submitErrors = 0
  var callbackErrors = 0
  var invalidPTS = 0
  var unexpectedCallbacks = 0
  var maxGap: UInt64 = 0
  var latency = Array(repeating: 0, count: soakHistogram.count + 1)
}

private final class SoakState: @unchecked Sendable {
  private struct Pending {
    let actualNS: UInt64
    let measured: Bool
  }

  private let fps: Int
  private let limit: Int
  private let lock = NSLock()
  private var bins: [SoakBin]
  private var pending: [Int64: Pending] = [:]
  private var lastValid: UInt64
  private var drainStart: UInt64?
  private var lateValid = 0
  private var drainValid = 0
  private var lateInvalid = 0
  private var syncDrops = 0
  private var measuredValid = 0
  private var measuredSubmitted = 0
  let startNS: UInt64
  let stopNS: UInt64

  init(fps: Int, startNS: UInt64, binCount: Int) {
    self.bins = Array(repeating: SoakBin(), count: binCount)
    self.fps = fps
    self.limit = max(8, fps * 5)
    self.startNS = startNS
    self.lastValid = startNS
    self.stopNS = startNS + UInt64(binCount) * soakBinNS
  }

  private func wallBin(_ now: UInt64) -> Int? {
    guard now >= startNS, now < stopNS else { return nil }
    return Int((now - startNS) / soakBinNS)
  }

  private func inputBin(_ tick: Int64) -> Int? {
    let n = tick - Int64(fps * 2)
    guard n >= 0 else { return nil }
    let bin = Int(n) / (fps * soakBinSeconds)
    return bin < bins.count ? bin : nil
  }

  func reserve(tick: Int64, actualNS: UInt64, nextSlotNS: UInt64) -> Bool {
    lock.withLock {
      let bin = inputBin(tick)
      if actualNS >= nextSlotNS {
        if let bin { bins[bin].miss += 1 }
        return false
      }
      if pending.count >= limit {
        if let bin { bins[bin].backpressure += 1 }
        return false
      }
      pending[tick] = Pending(actualNS: actualNS, measured: bin != nil)
      if let bin {
        bins[bin].submitted += 1
        measuredSubmitted += 1
      }
      return true
    }
  }

  func submitResult(_ pts: CMTime, _ status: OSStatus, _ flags: VTEncodeInfoFlags) {
    guard status != 0 || flags.contains(.frameDropped) else { return }
    lock.withLock {
      pending.removeValue(forKey: pts.value)
      if let bin = inputBin(pts.value) {
        if status != 0 { bins[bin].submitErrors += 1 }
        if flags.contains(.frameDropped) { syncDrops += 1 }
      }
    }
  }

  func output(_ info: VideoEncoder.BenchmarkOutput) {
    lock.withLock {
      // Timestamp in the same critical section as the bin write so a callback
      // cannot alter a prior bin after that bin was emitted. Encoder callback
      // latency itself retains the submit-to-callback monotonic measurement.
      let now = DispatchTime.now().uptimeNanoseconds
      let bin = wallBin(now)
      guard let entry = pending.removeValue(forKey: info.submitted.value) else {
        if inputBin(info.submitted.value) != nil, let bin { bins[bin].unexpectedCallbacks += 1 }
        return
      }
      guard entry.measured else { return }
      let dropped = info.flags.contains(.frameDropped)
      let validPTS = info.returned.map {
        $0.isNumeric && CMTimeCompare($0, info.submitted) == 0
      } ?? false
      let valid = info.status == 0 && !dropped && validPTS &&
        info.hasVCL && info.payloadBytes > 0 && (info.millis?.isFinite ?? false) &&
        (info.millis ?? -1) >= 0
      guard let bin else {
        if now >= stopNS {
          if !valid {
            lateInvalid += 1
          } else if drainStart != nil {
            drainValid += 1
          } else {
            lateValid += 1
          }
        }
        return
      }
      if dropped {
        bins[bin].drop += 1
      } else if info.status != 0 || !info.hasVCL || info.payloadBytes <= 0 {
        bins[bin].callbackErrors += 1
      } else if !validPTS {
        bins[bin].invalidPTS += 1
      } else if !valid {
        bins[bin].callbackErrors += 1
      } else if let millis = info.millis {
        bins[bin].valid += 1
        measuredValid += 1
        let bucket = soakHistogram.firstIndex { millis <= $0 } ?? soakHistogram.count
        bins[bin].latency[bucket] += 1
        bins[bin].maxGap = max(bins[bin].maxGap, now - lastValid)
        lastValid = now
      }
    }
  }

  func markDrain() {
    lock.withLock { drainStart = DispatchTime.now().uptimeNanoseconds }
  }

  func snapshot(seq: Int) -> [String: Any] {
    lock.withLock {
      let now = DispatchTime.now().uptimeNanoseconds
      let boundary = startNS + UInt64(seq) * soakBinNS
      let bin = bins[seq - 1]
      let oldest = pending.values.lazy.map(\.actualNS).min()
      // A subsequent-bin completion may already have closed the earlier stall;
      // maxGap records the crossing age in the bin receiving the next output.
      let tailGap = lastValid < boundary ? boundary - lastValid : 0
      return [
        "kind": "bin", "seq": seq, "expected": fps * soakBinSeconds,
        "submitted": bin.submitted, "valid": bin.valid, "drop": bin.drop,
        "miss": bin.miss, "backpressure": bin.backpressure,
        "submit_errors": bin.submitErrors, "callback_errors": bin.callbackErrors,
        "invalid_pts": bin.invalidPTS, "unexpected_callbacks": bin.unexpectedCallbacks,
        "latency_hist": bin.latency, "pending": pending.count,
        "oldest_pending_ns": oldest.map { now - $0 } ?? 0,
        "max_completion_gap_ns": max(bin.maxGap, tailGap), "observed_ns": now,
      ]
    }
  }

  func finish(status: OSStatus, count: Int) -> [String: Any] {
    lock.withLock {
      ["kind": "end", "status": status, "bins_completed": count,
       "pending": pending.values.filter(\.measured).count, "late_valid": lateValid,
       "drain_valid": drainValid, "late_invalid": lateInvalid, "sync_drops": syncDrops,
       "measured_submitted": measuredSubmitted, "measured_valid_in_window": measuredValid]
    }
  }
}

private func emitSoak(_ value: [String: Any]) throws {
  let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
  print(String(decoding: data, as: UTF8.self))
  fflush(stdout)
}

// Bounded long-mode evidence. Keep log off the per-frame hot path, and flush
// each complete bin so an outer watchdog can retain abnormal-stop evidence.
func runEncoderSoak(fps: Int, smoke: Bool) throws {
  let binCount = smoke ? smokeSoakBins : productionSoakBins
  let emitStart: [String: Any] = [
    "kind": "start", "fps": fps, "warmup_ns": soakWarmNS,
    "bin_seconds": soakBinSeconds, "total_bins": binCount, "hist_upper_ms": soakHistogram,
    "profile": smoke ? "smoke" : "soak",
    "resolution": [width, height], "bitrate": 10_000_000,
  ]
  try emitSoak(emitStart)
  let pool = try makePool()
  let ring = try (0..<12).map { try frame(pool, tick: $0 * 11) }
  let encoder = VideoEncoder(width: width, height: height, profile: (fps, 10_000_000),
                             send: { _, _, _ in }, onEncoded: { _, _ in })
  var invalidated = false
  defer { if !invalidated { encoder.invalidate() } }
  let status = encoder.benchmarkCreateStatus ?? -1
  let prepare = encoder.benchmarkPrepareStatus ?? -1
  guard status == 0, prepare == 0 else {
    try emitSoak(["kind": "end", "status": status != 0 ? status : prepare, "bins_completed": 0,
                  "pending": 0, "late_valid": 0, "drain_valid": 0, "sync_drops": 0])
    return
  }
  let start = DispatchTime.now().uptimeNanoseconds + 200_000_000
  let state = SoakState(fps: fps, startNS: start + soakWarmNS, binCount: binCount)
  encoder.benchmarkSubmitStatus = { state.submitResult($0, $1, $2) }
  encoder.benchmarkOutput = { state.output($0) }
  func runSlot(_ tick: Int) {
    let deadline = start + UInt64(tick) * 1_000_000_000 / UInt64(fps)
    let next = start + UInt64(tick + 1) * 1_000_000_000 / UInt64(fps)
    waitUntil(deadline)
    let actual = DispatchTime.now().uptimeNanoseconds
    guard state.reserve(tick: Int64(tick), actualNS: actual, nextSlotNS: next) else { return }
    encoder.encode(ring[tick % ring.count],
                   pts: CMTime(value: Int64(tick), timescale: CMTimeScale(fps)))
  }
  let warmCount = fps * 2
  for tick in 0..<warmCount { runSlot(tick) }
  for seq in 1...binCount {
    let first = warmCount + (seq - 1) * soakBinSeconds * fps
    let last = first + soakBinSeconds * fps
    for tick in first..<last { runSlot(tick) }
    waitUntil(state.startNS + UInt64(seq) * soakBinNS)
    try emitSoak(state.snapshot(seq: seq))
  }
  state.markDrain()
  encoder.invalidate()
  invalidated = true
  try emitSoak(state.finish(status: encoder.benchmarkDrainStatus ?? -1, count: binCount))
}
