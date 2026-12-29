import Foundation
import CoreMedia
import CoreVideo
import VideoToolbox

typealias Reply = (OSStatus, VTDecodeInfoFlags, CVImageBuffer?, CMTime, CMTime) -> Void
final class Driver {
  var native = false
  var pending: [UInt64: Reply] = [:]
  var submissions: [UInt64] = []
  var immediate: OSStatus = noErr
  var image: CVPixelBuffer?
  static var current: Driver?
  func deliver(_ ID: UInt64, status: OSStatus = noErr, imagePresent: Bool = true) {
    guard let cb = pending.removeValue(forKey: ID) else { return }
    cb(status, [], imagePresent ? image : nil, CMTime(value: Int64(ID), timescale: 60), .invalid)
  }
}
func decodeFrameForChecks(_ session: VTDecompressionSession, sampleBuffer: CMSampleBuffer, flags: VTDecodeFrameFlags,
                    infoFlagsOut: UnsafeMutablePointer<VTDecodeInfoFlags>?, outputHandler: @escaping Reply) -> OSStatus {
  guard let test = Driver.current, !test.native else {
    return VTDecompressionSessionDecodeFrame(session, sampleBuffer: sampleBuffer, flags: flags,
                                             infoFlagsOut: infoFlagsOut, outputHandler: outputHandler)
  }
  let seq = UInt64(CMSampleBufferGetPresentationTimeStamp(sampleBuffer).value)
  test.submissions.append(seq)
  let result = test.immediate; test.immediate = noErr
  if result == noErr { test.pending[seq] = outputHandler }
  return result
}
enum Failed: Error { case condition(String) }
func require(_ s: @autoclosure () -> Bool, _ m: String) throws {
  guard s() else { throw Failed.condition(m) }
}
final class Output {
  let lock = NSLock()
  var pictures: [(Data, Bool)] = []
  var pictureTimes: [Int64] = []
  var frames: [UInt64] = []
}
func makeSamples(width: Int) throws -> (key: Data, inter: Data, image: CVPixelBuffer) {
  let height = 1080
  var raw: CVPixelBuffer?
  let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
  try require(CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs, &raw) == noErr, "pixel buffer")
  guard let raw else { throw Failed.condition("no pixel buffer") }
  let out = Output()
  let encoder = VideoEncoder(width: width, height: height, profile: (fps: 60, bitrate: 10_000_000), send: { b,k,stamp in
    out.lock.withLock {
      out.pictures.append((b,k))
      out.pictureTimes.append(stamp)
    }
  }, onEncoded: {_,_ in })
  try require(encoder.benchmarkReadback()["hardware"] == "hardware", "encoder must use hardware")
  for n in 0..<6 {
    var item: CVPixelBuffer?
    try require(CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs, &item) == noErr, "fixture pixel buffer")
    guard let raw = item else { throw Failed.condition("fixture missing pixels") }
    try require(CVPixelBufferLockBaseAddress(raw, []) == noErr, "pixel lock")
    memset(CVPixelBufferGetBaseAddress(raw), Int32(15 + n * 3), CVPixelBufferGetBytesPerRow(raw)*height)
    CVPixelBufferUnlockBaseAddress(raw, [])
    encoder.encode(raw, pts: CMTime(value: Int64(n), timescale: 60), pictureMicros: Int64(n))
    usleep(25_000)
  }
  encoder.invalidate()
  try require(encoder.benchmarkDrainStatus == 0, "fixture drain")
  let pictures = out.lock.withLock { out.pictures }
  try require(pictures.count == 6, "all six encoded fixture pictures")
  try require(out.lock.withLock { out.pictureTimes.sorted() } == [0, 1, 2, 3, 4, 5],
              "VT must preserve capture stamps including invalid geometry")
  guard let key = pictures.first(where: {$0.1})?.0, let inter = pictures.first(where: {!$0.1})?.0 else {
    throw Failed.condition("need key and nonkey")
  }
  return (key, inter, raw)
}
let ordinary = kVTVideoDecoderNotAvailableNowErr
func check(_ kind: String, _ a: (key: Data, inter: Data, image: CVPixelBuffer), _ alternate: (key: Data, inter: Data, image: CVPixelBuffer)) throws {
  let test = Driver(); test.image = a.image; Driver.current = test
  let decoder = VideoDecoder()
  defer { decoder.invalidate(); Driver.current = nil }
  let output = Output()
  decoder.onFrame = { _,_,f,_ in output.lock.withLock { output.frames.append(f.sequence) } }
  func send(_ ID: UInt64, _ key: Bool = false, _ other: Bool = false) {
    decoder.decode(.init(stream: 1, sequence: ID, keyframe: key, bytes: other ? (key ? alternate.key : alternate.inter) : (key ? a.key : a.inter), sentMicros: 0, firstChunkMicros: 0, assembledMicros: 0, chunks: 1, duplicates: 0, missingBefore: 0))
  }
  if kind == "nativeClean" {
    test.native = true
    send(1, true); send(2)
    for _ in 0..<50 where output.lock.withLock({output.frames.count < 2}) { usleep(10_000) }
    try require(output.lock.withLock { output.frames.sorted() == [1,2] }, "clean native key/inter must decode")
    return
  }
  if kind == "queuedFormat" || kind == "queuedClose" {
    final class Mailbox {
      let lock = NSLock()
      var frames: [(UInt64, UInt64)] = []
    }
    let mailbox = Mailbox()
    decoder.onFrame = { _,_,f,epoch in mailbox.lock.withLock { mailbox.frames.append((f.sequence, epoch)) } }
    send(1,true)
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.global().async { test.deliver(1); done.signal() }
    try require(done.wait(timeout: .now()+2) == .success, "background callback delivered")
    if kind == "queuedFormat" { send(2,true,true); test.deliver(2) }
    else { decoder.invalidate() }
    let buffered = mailbox.lock.withLock { mailbox.frames }
    try require(buffered.map {$0.0} == (kind == "queuedFormat" ? [1,2] : [1]), "fixture callback order")
    let accepted = buffered.filter { decoder.canPresent($0.1) }.map {$0.0}
    try require(accepted == (kind == "queuedFormat" ? [2] : []), "old callback not accepted by main sink")
    return
  }
  send(1, true); test.deliver(1)
  try require(test.submissions == [1], "key starts session")
  switch kind {
  case "sameFormat":
    send(2); test.deliver(2, status: ordinary, imagePresent: false)
    send(3); try require(!test.submissions.contains(3), "wait after failure")
    send(4, true); test.deliver(4); send(5); test.deliver(5)
    try require(test.submissions.contains(5) && output.frames.contains(5), "successful same-format key must restore later interframe")
  case "badKey":
    test.immediate = ordinary; send(2); send(3); try require(!test.submissions.contains(3), "sync error waits")
    send(4, true); test.deliver(4, status: ordinary, imagePresent: false)
    send(5); try require(!test.submissions.contains(5), "bad key cannot restore interframe")
    send(6, true); test.deliver(6, imagePresent: false)
    send(7); try require(!test.submissions.contains(7), "nil image cannot restore interframe")
  case "lateOlder":
    send(2); send(3); test.deliver(3, status: ordinary, imagePresent: false)
    send(4,true); test.deliver(4)
    test.deliver(2, status: ordinary, imagePresent: false)
    send(5); try require(test.submissions.contains(5), "late older error must not undo newer confirmed recovery")
  case "lateSuccess":
    send(2,true)
    send(3); test.deliver(3,status:ordinary,imagePresent:false)
    test.deliver(2); send(4)
    try require(!test.submissions.contains(4), "older key success must not clear newer failure")
  case "formatSwitch":
    send(2)
    send(3,true,true); test.deliver(3)
    test.deliver(2,status:ordinary,imagePresent:false)
    send(4,false,true)
    try require(test.submissions.contains(4), "old format callback must not gate new session")
  case "invalidate":
    send(2)
    decoder.invalidate()
    send(3,true); test.deliver(3)
    test.deliver(2,status:ordinary,imagePresent:false)
    send(4)
    try require(test.submissions.contains(4), "invalidated callback must not gate replacement session")
  default: throw Failed.condition("unknown case")
  }
}
@main enum Run {
  static func main() throws {
    let a = try makeSamples(width:1920), b = try makeSamples(width:2048)
    let kinds = ["nativeClean","sameFormat","badKey","lateOlder","lateSuccess","formatSwitch","invalidate","queuedFormat","queuedClose"]
    var failures = 0
    for x in kinds {
      do { try check(x,a,b); print("PASS",x) }
      catch { failures += 1; print("FAIL",x,error) }
    }
    print("\(kinds.count-failures)/\(kinds.count) passed")
    if failures != 0 { exit(1) }
  }
}
