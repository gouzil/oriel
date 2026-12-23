import CoreMedia
import CoreVideo
import Darwin
import Dispatch
import Foundation

final class ProbeLog: @unchecked Sendable {
  private let lock = NSLock()
  private var rows: [String] = []
  func add(_ row: String) { lock.withLock { rows.append(row) } }
  func snapshot() -> [String] { lock.withLock { rows } }
}
let probe = ProbeLog()
let width = 1920, height = 1080
enum ProbeError: Error { case pool(CVReturn), buffer(CVReturn), lock(CVReturn), base, update, pace, flags, session, drain(OSStatus?) }
func makePool() throws -> CVPixelBufferPool {
  var pool: CVPixelBufferPool?
  let attrs: [CFString: Any] = [
    kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
    kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
    kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
    kCVPixelBufferMetalCompatibilityKey: true,
  ]
  let status = CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &pool)
  guard status == kCVReturnSuccess, let pool else { throw ProbeError.pool(status) }
  return pool
}
func frame(_ pool: CVPixelBufferPool, tick: Int) throws -> CVPixelBuffer {
  var pb: CVPixelBuffer?
  let aux: [CFString: Any] = [kCVPixelBufferPoolAllocationThresholdKey: 16]
  let status = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(
    kCFAllocatorDefault, pool, aux as CFDictionary, &pb)
  guard status == kCVReturnSuccess, let pb else { throw ProbeError.buffer(status) }
  let lock = CVPixelBufferLockBaseAddress(pb, [])
  guard lock == kCVReturnSuccess else { throw ProbeError.lock(lock) }
  defer { CVPixelBufferUnlockBaseAddress(pb, []) }
  guard let base = CVPixelBufferGetBaseAddress(pb) else { throw ProbeError.base }
  let stride = CVPixelBufferGetBytesPerRow(pb)
  let left = (tick * 9) % (width - 192), top = (tick * 5) % (height - 140)
  for y in 0..<height {
    let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt32.self)
    let stripe: UInt32 = ((y + tick) % 32 < 16) ? 0xff424258 : 0xff667078
    for x in 0..<width {
      row[x] = (left..<left + 192).contains(x) && (top..<top + 140).contains(y)
        ? 0xff54dcb0 : stripe
    }
  }
  return pb
}

struct Trial {
  let name: String
  let initial: VideoQuality
  let final: VideoQuality

  var initialProfile: (fps: Int, bitrate: Int) { initial.profile(active: true) }
  var finalProfile: (fps: Int, bitrate: Int) { final.profile(active: true) }
}
let fresh = Trial(name: "fresh", initial: .smooth, final: .smooth)
let up = Trial(name: "switch", initial: .still, final: .smooth)
let fresh30 = Trial(name: "fresh30", initial: .balanced, final: .balanced)
let fresh15 = Trial(name: "fresh15", initial: .still, final: .still)
let down15 = Trial(name: "down15", initial: .smooth, final: .still)

func recordHints(_ name: String, phase: String, values: [String: String]) {
  for key in ["MaxKeyFrameInterval", "MaxKeyFrameIntervalDuration", "ExpectedFrameRate", "AverageBitRate", "hardware"] {
    let status = values[key + "_status"] ?? "-"
    let value = status == "0" ? (values[key] ?? "-") : "-"
    probe.add("\(name)\thint\t\(phase)\t\(key)\t\(status)\t\(value)")
  }
}

func run(_ trial: Trial, pool: CVPixelBufferPool) throws {
  let name = trial.name
  let initial = trial.initialProfile, final = trial.finalProfile
  if name == "fresh" || name == "switch" {
    probe.add("\(name)\ttrial\t\(initial.fps)")
  } else {
    probe.add("\(name)\ttrial\t\(initial.fps)\t\(final.fps)\t\(initial.fps)")
  }
  let encoder = VideoEncoder(width: width, height: height, profile: initial,
                             send: { _, _, _ in }, onEncoded: { _, _ in })
  var invalidated = false
  defer { if !invalidated { encoder.invalidate() } }
  probe.add("\(name)\tcreate\t\(encoder.benchmarkCreateStatus.map { String($0) } ?? "-")")
  for (key, status) in encoder.benchmarkCreateProperties {
    probe.add("\(name)\tcreate-property\t\(key)\t\(status)")
  }
  probe.add("\(name)\tprepare\t\(encoder.benchmarkPrepareStatus.map { String($0) } ?? "-")")
  let readback = encoder.benchmarkReadback()
  recordHints(name, phase: "prepared", values: readback)
  guard readback["session"] == "available" else { throw ProbeError.session }
  encoder.benchmarkSubmitStatus = { pts, status, flags in
    probe.add("\(name)\tsubmit\t\(pts.value)\t\(status)\t\(flags.rawValue)")
  }
  encoder.benchmarkOutput = { output in
    let n = output.submitted.value
    probe.add("\(name)\tcallback\t\(n)\t\(output.status)\t\(output.flags.rawValue)\t\(output.returned?.value.description ?? "-")\t\(output.returned?.timescale.description ?? "-")")
    if let millis = output.millis, output.payloadBytes > 0 {
      probe.add("\(name)\tpayload\t\(n)\t\(output.hasVCL ? 1 : 0)\t\(output.keyframe ? 1 : 0)\t\(output.payloadBytes)\t\(millis)")
    }
  }
  let start = DispatchTime.now().uptimeNanoseconds + 200_000_000
  let end = final.fps == 15 ? 720 : 420
  for tick in 0..<end {
    let fps = tick < 120 ? initial.fps : final.fps
    if tick % (60 / fps) != 0 { continue }
    let target = start + UInt64(tick) * 1_000_000_000 / 60
    guard DispatchTime.now().uptimeNanoseconds < target + 100_000_000 else { throw ProbeError.pace }
    let pb = try frame(pool, tick: tick)
    let now = DispatchTime.now().uptimeNanoseconds
    if now < target {
      let delayUS = (target - now) / 1000
      if delayUS > 0 { usleep(useconds_t(delayUS)) }
    }
    if tick == 120 {
      let updated = encoder.update(profile: final)
      probe.add("\(name)\tupdate\t\(final.fps)\t\(final.bitrate)\t\(encoder.benchmarkUpdateStatus.map { String($0) } ?? "-")")
      recordHints(name, phase: "updated", values: encoder.benchmarkReadback())
      guard updated else { throw ProbeError.update }
    }
    let actual = DispatchTime.now().uptimeNanoseconds
    probe.add("\(name)\tpace\t\(tick)\t\(target)\t\(actual)")
    guard actual < target + 100_000_000 else { throw ProbeError.pace }
    encoder.encode(pb, pts: CMTime(value: Int64(tick), timescale: 60))
  }
  // Complete pending callbacks while the observer and encoder still exist.
  encoder.invalidate()
  invalidated = true
  guard encoder.benchmarkDrainStatus == 0 else {
    throw ProbeError.drain(encoder.benchmarkDrainStatus)
  }
}


struct StressConfig {
  let fps: Int
  let scale: Int = 2400
  let warmSeconds: Int = 2
  let bitrate: Int = 10_000_000
  var name: String { "stress\(fps)" }
  var warmTicks: Int { warmSeconds * scale }
  var measuredTicks: Int { (fps == 1 ? 30 : 5) * scale }
  var stepTicks: Int { scale / fps }
  var spanTicks: Int { warmTicks + measuredTicks }

  func nanoseconds(_ ticks: Int) -> UInt64 {
    UInt64(ticks) * 1_000_000_000 / UInt64(scale)
  }
}

func waitUntil(_ deadline: UInt64) {
  while true {
    let now = DispatchTime.now().uptimeNanoseconds
    if now >= deadline { return }
    let micros = min((deadline - now) / 1000, 100_000)
    if micros != 0 { usleep(useconds_t(micros)) }
  }
}

func runStress(_ config: StressConfig, frames: [CVPixelBuffer]) {
  let name = config.name
  probe.add("\(name)\tconfig\t\(config.fps)\t\(config.warmTicks)\t\(config.measuredTicks)\t\(config.scale)\t\(width)\t\(height)\t\(config.bitrate)")
  let encoder = VideoEncoder(width: width, height: height,
      profile: (config.fps, config.bitrate), send: { _, _, _ in }, onEncoded: { _, _ in })
  var invalidated = false
  defer { if !invalidated { encoder.invalidate() } }
  let create = encoder.benchmarkCreateStatus ?? -1
  probe.add("\(name)\tcreate\t\(create)")
  guard create == 0 else {
    probe.add("\(name)\tend\t\(create)")
    return
  }
  let prepare = encoder.benchmarkPrepareStatus ?? -1
  probe.add("\(name)\tprepare\t\(prepare)")
  recordHints(name, phase: "prepared", values: encoder.benchmarkReadback())
  guard prepare == 0 else {
    probe.add("\(name)\tend\t\(prepare)")
    return
  }
  encoder.benchmarkSubmitStatus = { pts, status, flags in
    probe.add("\(name)\tsubmit\t\(pts.value)\t\(status)\t\(flags.rawValue)")
  }
  encoder.benchmarkOutput = { output in
    probe.add("\(name)\tcallback\t\(output.submitted.value)\t\(output.status)\t\(output.flags.rawValue)\t\(output.returned?.value.description ?? "-")\t\(output.returned?.timescale.description ?? "-")\t\(output.completedNS)\t\(output.hasVCL ? 1 : 0)\t\(output.keyframe ? 1 : 0)\t\(output.payloadBytes)\t\(output.millis.map { String($0) } ?? "-")")
  }
  // The small immutable ring is pre-rendered before any trial starts. A late
  // slot is skipped after a full frame period rather than submitted in a burst.
  let start = DispatchTime.now().uptimeNanoseconds + 200_000_000
  let measuredStart = start + config.nanoseconds(config.warmTicks)
  let stop = start + config.nanoseconds(config.spanTicks)
  for tick in stride(from: 0, to: config.spanTicks, by: config.stepTicks) {
    let deadline = start + config.nanoseconds(tick)
    let next = start + config.nanoseconds(tick + config.stepTicks)
    waitUntil(deadline)
    let actual = DispatchTime.now().uptimeNanoseconds
    if actual >= next { continue }
    let frame = frames[(tick / config.stepTicks) % frames.count]
    encoder.encode(frame, pts: CMTime(value: Int64(tick), timescale: CMTimeScale(config.scale)))
    probe.add("\(name)\tpace\t\(tick)\t\(deadline)\t\(actual)")
  }
  // Keep late callbacks/flush from changing the exclusive wall measurement.
  waitUntil(stop)
  let drainStart = DispatchTime.now().uptimeNanoseconds
  encoder.invalidate()
  invalidated = true
  let drainEnd = DispatchTime.now().uptimeNanoseconds
  let status = encoder.benchmarkDrainStatus ?? -1
  probe.add("\(name)\twindow\t\(measuredStart)\t\(stop)\t\(drainEnd)")
  probe.add("\(name)\tdrain\t\(drainStart)\t\(status)")
  probe.add("\(name)\tend\t\(status)")
}

func runEncoderSlots() {
  var encoders: [VideoEncoder] = []
  defer { encoders.forEach { $0.invalidate() } }
  for slot in 1...16 {
    let encoder = VideoEncoder(
      width: 640, height: 360, profile: (15, 3_000_000), send: { _, _, _ in },
      onEncoded: { _, _ in })
    probe.add(
      "slots\tcreate\t\(slot)\t\(encoder.benchmarkCreateStatus.map(String.init) ?? "-")"
        + "\t\(encoder.benchmarkPrepareStatus.map(String.init) ?? "-")\t\(encoder.isAvailable ? 1 : 0)")
    guard encoder.isAvailable else {
      encoder.invalidate()
      return
    }
    encoders.append(encoder)
  }
}

struct ConcurrentConfig {
  let streams: Int
  let fps: Int
  let bitrate: Int
  let seconds: Int
}

func runConcurrent(_ config: ConcurrentConfig, frames: [CVPixelBuffer]) {
  let label = "concurrent\(config.streams)"
  let lock = NSLock()
  var counts = Array(repeating: 0, count: config.streams)
  var bytes = Array(repeating: 0, count: config.streams)
  let encoders = (0..<config.streams).map { index in
    VideoEncoder(
      width: width, height: height, profile: (config.fps, config.bitrate),
      send: { _, _, _ in },
      onEncoded: { _, byteCount in
        lock.withLock {
          counts[index] += 1
          bytes[index] += byteCount
        }
      })
  }
  var invalidated = false
  defer {
    if !invalidated {
      encoders.forEach { $0.invalidate() }
    }
  }
  let available = encoders.filter(\.isAvailable).count
  for (index, encoder) in encoders.enumerated() {
    probe.add(
      "\(label)\tcreate\t\(index + 1)\t\(encoder.benchmarkCreateStatus.map(String.init) ?? "-")"
        + "\t\(encoder.benchmarkPrepareStatus.map(String.init) ?? "-")")
  }
  probe.add("\(label)\tconfig\t\(config.streams)\t\(config.fps)\t\(config.bitrate)\t\(config.seconds)\t\(available)")
  guard available == config.streams else { return }

  let scale = 60
  let step = scale / config.fps
  let totalTicks = config.seconds * scale
  let start = DispatchTime.now().uptimeNanoseconds + 300_000_000
  for tick in stride(from: 0, to: totalTicks, by: step) {
    waitUntil(start + UInt64(tick) * 1_000_000_000 / UInt64(scale))
    let frame = frames[(tick / step) % frames.count]
    for encoder in encoders {
      encoder.encode(frame, pts: CMTime(value: Int64(tick), timescale: CMTimeScale(scale)))
    }
  }
  waitUntil(start + UInt64(totalTicks) * 1_000_000_000 / UInt64(scale))
  let drainStart = DispatchTime.now().uptimeNanoseconds
  encoders.forEach { $0.invalidate() }
  invalidated = true
  let drainEnd = DispatchTime.now().uptimeNanoseconds
  let snapshot = lock.withLock { (counts, bytes) }
  let expected = config.fps * config.seconds
  let minimum = snapshot.0.min() ?? 0
  let maximum = snapshot.0.max() ?? 0
  let totalMbps = Double(snapshot.1.reduce(0, +)) * 8 / Double(config.seconds) / 1_000_000
  probe.add(
    "\(label)\tresult\t\(config.streams)\t\(config.fps)\t\(expected)\t\(snapshot.0.reduce(0, +))"
      + "\t\(minimum)\t\(maximum)\t\(String(format: "%.2f", totalMbps))\t\(drainEnd - drainStart)")
}

@main enum EncoderBenchmark {
  static func main() {
    do {
      let args = Array(CommandLine.arguments.dropFirst())
      let modes = args.filter { $0 != "--reverse" }
      guard args.filter({ $0 == "--reverse" }).count <= 1 else { throw ProbeError.flags }
      if modes == ["--encoder-slots"] {
        guard !args.contains("--reverse") else { throw ProbeError.flags }
        runEncoderSlots()
        for row in probe.snapshot() { print(row) }
        return
      }
      if modes == ["--concurrent-ladder"] {
        guard !args.contains("--reverse") else { throw ProbeError.flags }
        let pool = try makePool()
        let ring = try (0..<4).map { try frame(pool, tick: $0 * 17) }
        let configs = [
          ConcurrentConfig(streams: 1, fps: 60, bitrate: 10_000_000, seconds: 3),
          ConcurrentConfig(streams: 2, fps: 60, bitrate: 10_000_000, seconds: 3),
          ConcurrentConfig(streams: 5, fps: 30, bitrate: 6_000_000, seconds: 3),
          ConcurrentConfig(streams: 10, fps: 15, bitrate: 3_000_000, seconds: 3),
        ]
        for config in configs { runConcurrent(config, frames: ring) }
        for row in probe.snapshot() { print(row) }
        return
      }
      if let mode = modes.first, modes.count == 1,
         ["--soak", "--soak-1", "--soak-smoke", "--soak-smoke-1"].contains(mode) {
        guard !args.contains("--reverse") else { throw ProbeError.flags }
        let fps = mode.hasSuffix("-1") ? 1 : 60
        try runEncoderSoak(fps: fps, smoke: mode.hasPrefix("--soak-smoke"))
        return
      }
      if modes == ["--stress"] || modes == ["--stress-200"] {
        let pool = try makePool()
        // 12*1920*1080*4 BGRA bytes (~95 MiB) plus row padding and encoder resources.
        // Keep frames immutable while asynchronous VideoToolbox retains them.
        let ring = try (0..<12).map { try frame(pool, tick: $0 * 11) }
        let focused = modes == ["--stress-200"]
        guard !focused || !args.contains("--reverse") else { throw ProbeError.flags }
        let rates = focused ? [200] : [1, 60, 120, 160, 200]
        let ordered = args.contains("--reverse") ? Array(rates.reversed()) : rates
        for fps in ordered { runStress(StressConfig(fps: fps), frames: ring) }
        for row in probe.snapshot() { print(row) }
        return
      }
      let cases: [Trial]
      switch modes {
      case []: cases = [fresh, up, fresh30, fresh15, down15]
      case ["--switch"]: cases = [fresh, up]
      case ["--down"]: cases = [fresh15, down15]
      case ["--steady30"]: cases = [fresh30]
      default: throw ProbeError.flags
      }
      let ordered = args.contains("--reverse") ? Array(cases.reversed()) : cases
      let pool = try makePool()
      for trial in ordered { try run(trial, pool: pool) }
      for row in probe.snapshot() { print(row) }
    } catch {
      for row in probe.snapshot() { print(row) }
      fputs("encoder benchmark incomplete: \(error)\n", stderr)
      exit(1)
    }
  }
}
