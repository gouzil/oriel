import Foundation

struct LocalIdentity: Codable {
  let certificate: Data
  let privateKey: Data

  static func generate() throws -> Self {
    let id = try createIdentity()
    return Self(certificate: id.certificate, privateKey: id.privateKey)
  }
}

struct DiscoveredMac: Identifiable {
  let id: String
  let name: String
  let certificate: Data
  let addresses: [String]

  init(name: String, certificate: Data, addresses: [String]) throws {
    self.id = try publicKeyPin(certificate: certificate)
    self.name = name
    self.certificate = certificate
    self.addresses = addresses
  }
}

/// Only this layer knows about UniFFI. All control messages use one ordered
/// bidirectional stream so an access change precedes any later preview.
final class LocalTransport {
  private let node: Node
  let port: UInt16

  init(identity: LocalIdentity, address: String) async throws {
    let credentials = DeviceIdentity(
      certificate: identity.certificate, privateKey: identity.privateKey)
    node = try await listen(identity: credentials, address: address)
    port = try node.port()
  }

  func accept() async throws -> ControlChannel {
    ControlChannel(try await node.accept())
  }

  func connect(to mac: DiscoveredMac) async throws -> ControlChannel {
    var lastError: Error = SharingError.unreachable
    for address in mac.addresses {
      try Task.checkCancellation()
      do {
        return ControlChannel(try await node.dial(address: address, certificate: mac.certificate))
      } catch { lastError = error }
    }
    throw lastError
  }

  func stop() { node.stop() }
}

final class ControlChannel {
  private let link: Link
  let peerPin: String
  let code: String
  let endpoints: String

  fileprivate init(_ link: Link) {
    self.link = link
    let info = link.info()
    peerPin = info.peerPin
    code = info.comparisonCode
    endpoints = "\(info.localAddress) → \(info.remoteAddress)"
  }

  func send<T: Encodable>(_ kind: MessageKind, _ body: T) throws {
    try link.send(packet: Packet(kind: kind.rawValue, payload: JSONEncoder().encode(body)))
  }

  func receive() async throws -> (UInt8, Data) {
    let packet = try await link.receive()
    return (packet.kind, packet.payload)
  }

  /// Starts the lossy picture reader. Frames may arrive on any thread.
  func startVideo(_ sink: FrameSink) throws { try link.startVideo(sink: sink) }

  func watchVideo(stream: UInt64) throws { try link.watchVideo(stream: stream) }
  func setVideoStreams(_ streams: [UInt64]) throws { try link.setVideoStreams(streams: streams) }
  func stopVideo() { link.stopVideo() }

  /// Copies one encoded HEVC picture into QUIC datagrams and returns the chunk
  /// count. Safe to call from the encoder callback thread.
  @discardableResult
  func sendFrame(_ data: Data, keyframe: Bool, stream: UInt64, fec: Bool = false) throws -> UInt32 {
    let sentMicros = Int64(Date().timeIntervalSince1970 * 1_000_000)
    if fec {
      return try link.sendFrameWithFec(
        stream: stream, frame: data, keyframe: keyframe, sentMicros: sentMicros, fec: true)
    }
    return try link.sendFrame(
      stream: stream, frame: data, keyframe: keyframe, sentMicros: sentMicros)
  }

  func videoCounters() -> VideoCounters { link.videoCounters() }

  func close() { link.close() }
}
