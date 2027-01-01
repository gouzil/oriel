import AppKit
import ApplicationServices
import Darwin
import Foundation
import ScreenCaptureKit
import Security

// A separate executable drives the production session and QUIC stack. Only
// the window/TCC provider and persistence location are replaced.
@MainActor
private final class FixtureWindows: WindowSource {
  var permissions = Permissions(recording: false, accessibility: false)
  var enumerations = 0
  var captures = 0
  var holdCapture = false

  func windows() async throws -> [WindowEntry] {
    enumerations += 1
    return [.init(id: "A", title: "Shared fixture"), .init(id: "B", title: "Private fixture")]
  }

  func preview(_ id: String) async throws -> Data {
    captures += 1
    let frame = "\(id)/\(captures)"
    while holdCapture { try await Task.sleep(for: .milliseconds(20)) }
    return Data(frame.utf8)
  }
}

// A controlled window inventory with no WindowServer, TCC or real pixels.
// Ordinary approved reads report that the synthetic source has no encoder.
@MainActor
private final class FixtureVideoWindows: WindowSource {
  let permissions = Permissions(recording: true, accessibility: false)
  private(set) var captureWindows: [String] = []
  func windows() async throws -> [WindowEntry] {
    [.init(id: "A", title: "Fixture A"), .init(id: "B", title: "Fixture B")]
  }

  func preview(_ id: String) async throws -> Data { Data("Synthetic \(id)".utf8) }

  func capture(_ id: String) async throws -> SCWindow {
    captureWindows.append(id)
    throw SharingError.unavailable
  }
}

// A source whose window inventory is slow or keeps failing, used to verify
// inventory liveness snapshots and the bounded enumeration grace period.
@MainActor
private final class FixtureStallingWindows: WindowSource {
  var permissions = Permissions(recording: true, accessibility: false)
  var delay: Duration = .zero
  var failuresBeforeSuccess = 0
  private(set) var enumerations = 0

  func windows() async throws -> [WindowEntry] {
    enumerations += 1
    if delay != .zero { try await Task.sleep(for: delay) }
    if enumerations <= failuresBeforeSuccess { throw SharingError.unavailable }
    return [.init(id: "A", title: "Stalled fixture")]
  }

  func preview(_ id: String) async throws -> Data { Data("Synthetic \(id)".utf8) }
}

@MainActor
private final class FixtureControlWindows: WindowSource {
  var permissions = Permissions(recording: true, accessibility: true)
  private(set) var events: [WindowControlEvent] = []

  func windows() async throws -> [WindowEntry] {
    [.init(id: "A", title: "Controlled fixture"), .init(id: "B", title: "Controlled fixture")]
  }
  func preview(_ id: String) async throws -> Data { Data("Synthetic \(id)".utf8) }
  func capture(_ id: String) async throws -> SCWindow { throw SharingError.unavailable }
  func prepareControl(_ id: String) async throws {}
  var availability: WindowControlAvailability = .available
  var gestureOutcome: WindowControlOutcome = .applied
  var gestureMessage = "已投递点击"
  var blockAvailability = false
  private(set) var availabilityEntered = false
  private var availabilityContinuation: CheckedContinuation<Void, Never>?

  func controlAvailability(_ id: String) async -> WindowControlAvailability {
    let value = availability
    if blockAvailability {
      blockAvailability = false
      availabilityEntered = true
      await withCheckedContinuation { availabilityContinuation = $0 }
    }
    return value
  }
  func releaseAvailability() {
    availabilityContinuation?.resume()
    availabilityContinuation = nil
  }
  func performControl(_ event: WindowControlEvent) async -> WindowControlResult {
    events.append(event)
    return WindowControlResult(
      id: event.id, revision: event.revision, sequence: event.sequence,
      outcome: gestureOutcome, message: gestureMessage)
  }
}

// A source whose window cannot be matched in the accessibility tree. Focus and
// input must report the real unavailability and never deliver an event.
@MainActor
private final class FixtureUnavailableControlWindows: WindowSource {
  var permissions = Permissions(recording: true, accessibility: true)
  private(set) var attempts = 0

  func windows() async throws -> [WindowEntry] { [.init(id: "A", title: "Unmatched fixture")] }
  func preview(_ id: String) async throws -> Data { Data("Synthetic \(id)".utf8) }
  func capture(_ id: String) async throws -> SCWindow { throw SharingError.unavailable }
  func prepareControl(_ id: String) async throws {}
  func controlAvailability(_ id: String) async -> WindowControlAvailability {
    .unavailable(SharingError.windowMismatch.localizedDescription)
  }
  func performControl(_ event: WindowControlEvent) async -> WindowControlResult {
    attempts += 1
    return WindowControlResult(
      id: event.id, revision: event.revision, sequence: event.sequence,
      outcome: .unavailable, message: SharingError.windowMismatch.localizedDescription)
  }
}
/// Marks the start of an ordinary approval save, letting the test assert
/// retirement precedes even a potentially slow write while the link survives.
@MainActor
private final class FixturePersistenceProbe {
  weak var model: SharingModel?
  var expectedRevokedPin: String?
  var checked = false

  func save(_ data: Data, at path: URL) throws {
    if let pin = expectedRevokedPin {
      precondition(model?.host == nil && model?.isWatching == false,
                   "The active session must already be retired when revocation persistence begins")
      precondition(model?.peerPin == pin,
                   "Keep the current link available to deliver the revocation notice")
      checked = true
      expectedRevokedPin = nil
    }
    try data.write(to: path, options: .atomic)
  }
}

@main
private enum AccessChecks {
  static func reply(_ value: [String: Any]) throws {
    var line = try JSONSerialization.data(withJSONObject: value)
    line.append(10)
    FileHandle.standardOutput.write(line)
  }

  private static func checkNearbyLabels() {
    func check(_ peer: PeerTrust?, _ status: String, _ action: String) {
      let labels = NearbyDeviceLabels(peer: peer)
      guard labels.status == status && labels.action == action else {
        print("FAIL  expected \(status) / \(action), got \(labels.status) / \(labels.action)")
        exit(1)
      }
    }
    check(nil, "待审批", "请求配对")
    var peer = PeerTrust(name: "Fixture")
    check(peer, "待审批", "请求配对")
    peer.approvedViewer = true
    check(peer, "已批准为接收机", "请求配对")
    peer.canConnectToSource = true
    check(peer, "已双向配对", "连接")
    peer.approvedViewer = false
    check(peer, "已配对", "连接")
    peer.canConnectToSource = false
    check(peer, "待审批", "请求配对")
    print("PASS  nearby status distinguishes pairing direction without changing the action")
  }

  @MainActor static func main() async throws {
    let args = CommandLine.arguments
    #if ORIEL_TESTING
    ViewerWindow.suppressPresentation = true
    #endif
    if args.dropFirst() == ["--check-nearby-labels"] {
      checkNearbyLabels()
      let first = try DiscoveredMac(
        name: "Studio", certificate: LocalIdentity.generate().certificate, addresses: ["192.0.2.1:1"])
      let second = try DiscoveredMac(
        name: "Studio", certificate: LocalIdentity.generate().certificate, addresses: ["192.0.2.2:1"])
      var peers = [first.id: PeerTrust(name: first.name, approvedViewer: true),
                   second.id: PeerTrust(name: second.name, canConnectToSource: true)]
      let both = [first, second]
      precondition(Discovery.availableSources(both, peers: peers).map(\.id) == [second.id])
      peers[first.id]?.canConnectToSource = true
      precondition(Discovery.availableSources(both, peers: peers).count == 2)
      peers.removeValue(forKey: second.id)
      precondition(Discovery.availableSources([second], peers: peers).isEmpty)
      return
    }
    if args.dropFirst() == ["--check-keychain"] {
      try checkKeychain()
      return
    }
    if args.dropFirst() == ["--check-video-loopback"] {
      try await checkOrdinaryVideoRequests()
      return
    }
    if args.dropFirst() == ["--check-video-start-retry"] {
      try await checkVideoStartRetry()
      return
    }
    if args.dropFirst() == ["--check-scoped-video-compatibility"] {
      checkScopedVideoCompatibility()
      return
    }
    if args.dropFirst() == ["--check-scoped-video-schema"] {
      try checkScopedVideoSchema()
      return
    }
    if args.dropFirst() == ["--check-window-control-schema"] {
      try checkWindowControlSchema()
      return
    }
    if args.dropFirst() == ["--check-window-control-gate"] {
      checkWindowControlGate()
      return
    }
    if args.dropFirst() == ["--check-reconnect-backoff"] {
      checkReconnectBackoff()
      return
    }
    if args.dropFirst() == ["--check-dial-addresses"] {
      try await checkDialAddresses()
      return
    }
    if args.dropFirst() == ["--check-source-inventory"] {
      try await checkSourceInventory()
      return
    }
    if args.dropFirst() == ["--check-video-stream-quota"] {
      checkVideoStreamQuota()
      return
    }
    if args.dropFirst() == ["--check-window-control-loopback"] {
      try await checkWindowControlLoopback()
      return
    }
    if args.dropFirst() == ["--check-window-control-unavailable"] {
      try await checkWindowControlUnavailable()
      return
    }
    if args.dropFirst() == ["--check-gesture-classification"] {
      checkGestureClassification()
      return
    }
    if args.dropFirst() == ["--check-window-occlusion"] {
      checkWindowOcclusion()
      return
    }
    if args.dropFirst() == ["--check-scoped-video-gate"] {
      checkScopedVideoSendGate()
      return
    }
    if args.dropFirst() == ["--check-hevc-picture"] {
      checkHEVCPictureClassification()
      return
    }
    if args.dropFirst() == ["--check-capture-geometry"] {
      checkCaptureGeometry()
      return
    }
    if args.dropFirst() == ["--check-viewer-layout"] {
      checkViewerVideoLayout()
      return
    }
    if args.dropFirst() == ["--check-covered-click"] || args.dropFirst() == ["--check-open-click"] {
      checkCoveredClick(covered: args.last == "--check-covered-click")
      return
    }
    if args.dropFirst() == ["--check-ax-window-match"] {
      checkAXWindowMatch()
      return
    }
    let path = URL(fileURLWithPath: args[1])
    let data = FileManager.default.fileExists(atPath: path.path) ? try Data(contentsOf: path) : nil
    let probe = FixturePersistenceProbe()
    let store = try DeviceStore(data: data) { try probe.save($0, at: path) }
    let source = FixtureWindows()
    let model = SharingModel(name: args[2], store: store, windows: source)
    probe.model = model
    let bonjour = args.contains("--bonjour")
    if args.contains("--synthetic-video") { model.syntheticVideoForTesting = true }
    let discovery = Discovery(type: "_oriel-check._udp.")
    model.peerResolver = { [weak discovery] pin in
      discovery?.machines.first { $0.id == pin }
    }
    model.refreshPeer = { [weak discovery] _ in
      discovery?.refresh()
    }
    try await model.start(address: bonjour ? "[::]:0" : "[::1]:0")
    let port = model.transport!.port
    let cert = store.saved.identity.certificate
    if bonjour { discovery.start(name: model.name, port: port, certificate: cert) }
    try reply(["port": port, "cert": cert.base64EncodedString()])
    while let line = await Task.detached(operation: { readLine() }).value {
      do {
        let command = try JSONSerialization.jsonObject(with: Data(line.utf8)) as! [String: Any]
        let id = command["id"] as? String ?? "A"
        let enabled = command["enabled"] as? Bool ?? false
        switch command["op"] as? String {
        case "status":
          let access = model.host?.access ?? model.access
          var result: [String: Any] = [
            "phase": String(describing: model.phase), "code": model.code,
            "endpoints": model.endpoints, "notice": model.notice, "peers": model.peers.count,
            "preview": model.preview != nil,
            "frame": model.preview.flatMap { String(data: $0.image, encoding: .utf8) } ?? "",
            "reads": source.enumerations, "captures": source.captures,
            "localWindows": model.host?.windows.map(\.id) ?? [],
            "windows": access?.windows.map(\.window.title) ?? [],
            "pending": access?.windows.filter(\.controlRequested).map(\.id) ?? [],
            "control": access?.windows.filter(\.control).map(\.id) ?? [],
            "operation": model.operationResult?.rawValue ?? "",
            "connections": model.connectionCount,
            "accessRevision": access?.revision ?? 0,
            "inventoryReady": access?.inventoryReady ?? false,
            "watching": model.watchedCount,
            "watchingTitle": model.watchingTitle ?? "",
            "viewerProblem": model.viewerProblem ?? "",
            "retiredBeforeSave": probe.checked,
            "nearby": discovery.machines.map(\.name), "discoveryError": discovery.problem ?? "",
          ]
          result["recording"] = access?.permissions.recording
          result["ax"] = access?.permissions.accessibility
          try reply(result)
          continue
        case "connect":
          let mac: DiscoveredMac
          if bonjour {
            guard
              let found = discovery.machines.first(where: { $0.name == command["name"] as? String })
            else { throw SharingError.unreachable }
            mac = found
          } else {
            let addresses = command["addresses"] as? [String]
              ?? [command["address"] as! String]
            mac = try DiscoveredMac(
              name: command["name"] as! String,
              certificate: Data(base64Encoded: command["cert"] as! String)!,
              addresses: addresses)
          }
          model.connect(mac)
        case "match": model.confirmCode()
        case "approve": model.approve()
        case "end": model.end(EndReason(rawValue: command["reason"] as! String)!)
        case "revoke":
          let pin = model.peerPin ?? model.peers.keys.first!
          if command["checkBeforeSave"] as? Bool == true {
            precondition(model.host != nil && model.peerPin == pin,
                         "This fixture checks revocation of the active approved viewer")
            probe.expectedRevokedPin = pin
          }
          model.revoke(pin)
        case "permissions":
          source.permissions = Permissions(
            recording: command["recording"] as! Bool,
            accessibility: command["ax"] as! Bool)
        case "allowView": model.host?.allowViewing(id, allow: enabled)
        case "allowControl": model.host?.allowControl(id, allow: enabled)
        case "hold": source.holdCapture = enabled
        case "preview": model.request(.previewRequest, window: id)
        case "requestControl": model.request(.controlRequest, window: id)
        case "input": model.request(.input, window: id)
        case "resize": model.request(.resize, window: id)
        case "stop":
          model.stop()
          discovery.stop()
          try reply(["ok": true])
          return
        case "drop":
          model.dropLinkForTesting()
        case "watch":
          model.watch(window: id)
        default: throw SharingError.invalidMessage
        }
        try reply(["ok": true])
      } catch { try reply(["error": error.localizedDescription]) }
    }
    model.stop()
    discovery.stop()
  }

  // Uses only synthetic A/B, fresh in-memory pairing records, and loopback
  // transport. Each preview uses the current access revision and both are granted.
  @MainActor private static func checkOrdinaryVideoRequests() async throws {
    let sourceStore = try DeviceStore(data: nil) { _ in }
    let viewerStore = try DeviceStore(data: nil) { _ in }
    let listener = try await LocalTransport(identity: sourceStore.saved.identity, address: "[::1]:0")
    defer { listener.stop() }
    let dialer = try await LocalTransport(identity: viewerStore.saved.identity, address: "[::1]:0")
    defer { dialer.stop() }
    let target = try DiscoveredMac(
      name: "Synthetic source", certificate: sourceStore.saved.identity.certificate,
      addresses: ["[::1]:\(listener.port)"])
    async let accepted = listener.accept()
    let viewer = try await dialer.connect(to: target)
    defer { viewer.close() }
    // QUIC bidirectional streams only appear at the listener after the dialer
    // writes the first packet, as the regular viewer does during resume.
    try viewer.send(.hello, Hello(name: "Synthetic viewer", purpose: .resume, features: .supported))
    let source = try await accepted
    defer { source.close() }
    let (hello, _) = try await source.receive()
    precondition(hello == MessageKind.hello.rawValue)
    try sourceStore.update {
      $0[source.peerPin] = PeerTrust(name: "Synthetic viewer", approvedViewer: true,
                                     allowedWindows: ["A", "B"])
    }
    let windows = FixtureVideoWindows()
    let session = SourceSession(
      channel: source, features: .supported, store: sourceStore, source: windows
    ) { error in preconditionFailure("Unexpected source failure: \(error)") }
    defer { session.stop() }
    try session.start()

    // start() emits the empty initial snapshot, then enumeration emits A+B.
    for _ in 0..<2 {
      let (raw, _) = try await viewer.receive()
      precondition(raw == MessageKind.access.rawValue)
    }
    guard let access = session.access,
          Set(access.viewableWindows.map(\.id)) == ["A", "B"]
    else { preconditionFailure("Both ordinary fixture windows must be viewable") }

    for window in ["A", "B"] {
      try session.receive(.previewRequest, request: .init(id: window, revision: access.revision))
      let (raw, body) = try await viewer.receive()
      precondition(raw == MessageKind.preview.rawValue)
      let preview = try JSONDecoder().decode(WindowPreview.self, from: body)
      precondition(preview.request.id == window && preview.image == Data("Synthetic \(window)".utf8))
    }
    guard SessionFeatures.supported.contains(.scopedWindowVideo) else {
      print("PASS  approved A/B keep separate static previews on this OS")
      return
    }
    // Ordinary approved scoped requests give each fixture its own response.
    // The fixture has no real window to capture.
    do {
      for (index, window) in ["A", "B"].enumerated() {
        let stream = UInt64(index) + 1
        try session.requestVideo(.init(id: window, revision: access.revision, stream: stream))
        let (raw, body) = try await viewer.receive()
        precondition(raw == MessageKind.videoStarted.rawValue)
        let result = try JSONDecoder().decode(ScopedVideoStatus.self, from: body)
        precondition(result.id == window && result.stream == stream && !result.ok)
      }
      precondition(windows.captureWindows == ["A", "B"],
                   "each approved scoped request reached the synthetic capture provider")
    }
    // An already-authorized B selection can race an unrelated A grant
    // update. The source reports the already published revision only for
    // a legal stream and a window that is still granted.
    session.allowViewing("A", allow: false)
    let (updatedKind, updatedBody) = try await viewer.receive()
    precondition(updatedKind == MessageKind.access.rawValue)
    let updated = try JSONDecoder().decode(AccessSnapshot.self, from: updatedBody)
    let delayed = ScopedVideoRequest(id: "B", revision: access.revision, stream: 3)
    try session.requestVideo(delayed)
    let (rejectedKind, rejectedBody) = try await viewer.receive()
    precondition(rejectedKind == MessageKind.videoStarted.rawValue)
    let rejected = try JSONDecoder().decode(ScopedVideoStatus.self, from: rejectedBody)
    precondition(rejected.stream == delayed.stream && !rejected.ok
                   && rejected.retryRevision == updated.revision)
    precondition(windows.captureWindows == ["A", "B"])
    try session.requestVideo(.init(id: "B", revision: updated.revision, stream: 4))
    let (retryKind, retryBody) = try await viewer.receive()
    precondition(retryKind == MessageKind.videoStarted.rawValue)
    let retried = try JSONDecoder().decode(ScopedVideoStatus.self, from: retryBody)
    precondition(retried.stream == 4 && retried.id == "B" && !retried.ok)
    precondition(windows.captureWindows == ["A", "B", "B"])

    for invalid in [
      ScopedVideoRequest(id: "A", revision: access.revision, stream: 5),
      ScopedVideoRequest(id: "B", revision: access.revision, stream: 4),
      ScopedVideoRequest(id: "B", revision: updated.revision + 1, stream: 5),
    ] {
      try session.requestVideo(invalid)
      let (kind, data) = try await viewer.receive()
      precondition(kind == MessageKind.videoStarted.rawValue)
      let reply = try JSONDecoder().decode(ScopedVideoStatus.self, from: data)
      precondition(!reply.ok && reply.retryRevision == nil && reply.stream == invalid.stream)
    }
    precondition(windows.captureWindows == ["A", "B", "B"])

    // Verify the production Swift/Rust bridge labels ordinary synthetic data
    // on the authenticated loopback transport without invoking a decoder.
    let (frames, feed) = AsyncStream.makeStream(of: ReceivedFrame.self)
    defer { feed.finish() }
    try viewer.startVideo(FrameReceiver { frame in feed.yield(frame) })
    defer { viewer.stopVideo() }
    var pictures = frames.makeAsyncIterator()
    try viewer.setVideoStreams([1, 2])
    let first = Data("Synthetic A".utf8)
    let second = Data("Synthetic B".utf8)
    let firstCount = try source.sendFrame(first, keyframe: true, stream: 1)
    let secondCount = try source.sendFrame(second, keyframe: true, stream: 2)
    precondition(firstCount == 1 && secondCount == 1)
    var received: [UInt64: Data] = [:]
    for _ in 0..<2 {
      guard let picture = await pictures.next() else {
        preconditionFailure("Concurrent synthetic picture not delivered")
      }
      received[picture.stream] = picture.bytes
    }
    precondition(received == [1: first, 2: second])

    try viewer.setVideoStreams([1, 2, 3])
    let protected = Data("Synthetic FEC".utf8)
    let datagrams = try source.sendFrame(protected, keyframe: true, stream: 3, fec: true)
    precondition(datagrams == 2, "FEC adds one parity datagram per picture")
    guard let protectedPicture = await pictures.next() else {
      preconditionFailure("FEC synthetic picture not delivered")
    }
    precondition(protectedPicture.stream == 3 && protectedPicture.bytes == protected)
    print("PASS  approved windows stream concurrently and FEC preserves scoped pictures")
  }

  @MainActor private static func checkVideoStartRetry() async throws {
    guard SessionFeatures.supported.contains(.scopedWindowVideo) else { return }
    let identity = try LocalIdentity.generate()
    let listener = try await LocalTransport(identity: identity, address: "[::1]:0")
    defer { listener.stop() }
    let target = try DiscoveredMac(
      name: "Fixture", certificate: identity.certificate, addresses: ["[::1]:\(listener.port)"])
    let store = try DeviceStore(data: nil) { _ in }
    try store.update { $0[target.id] = PeerTrust(name: target.name, canConnectToSource: true) }
    let viewer = SharingModel(name: "Fixture viewer", store: store, windows: FixtureVideoWindows())
    // This peer exercises start responses without sending pictures.
    viewer.firstFrameTimeout = .seconds(60)
    try await viewer.start(address: "[::1]:0")
    defer { viewer.stop() }
    viewer.connect(target)
    let link = try await listener.accept()
    defer { link.close() }
    let (kind, _) = try await link.receive()
    precondition(kind == MessageKind.hello.rawValue)
    try link.send(.helloAck, Hello(name: target.name, purpose: .resume, features: .supported))

    func wait(_ message: String, until predicate: () -> Bool) async throws {
      let deadline = ContinuousClock.now + .seconds(8)
      while !predicate() {
        precondition(ContinuousClock.now < deadline, message)
        try await Task.sleep(for: .milliseconds(5))
      }
    }
    func publish(_ revision: UInt64, cGranted: Bool = true) throws {
      let ids = cGranted ? ["A", "B", "C"] : ["A", "B"]
      try link.send(.access, AccessSnapshot(
        permissions: Permissions(recording: true, accessibility: false),
        windows: ids.map {
          SharedWindow(window: .init(id: $0, title: $0), control: false, controlRequested: false)
        }, revision: revision))
    }
    func start(_ id: String, revision: UInt64, stream: UInt64) async throws -> ScopedVideoRequest {
      let (raw, body) = try await link.receive()
      precondition(raw == MessageKind.videoStart.rawValue, "Expected start for \(id), received kind \(raw)")
      let request = try JSONDecoder().decode(ScopedVideoRequest.self, from: body)
      precondition(request.id == id && request.revision == revision && request.stream == stream)
      return request
    }
    func reply(_ request: ScopedVideoRequest, retry: UInt64? = nil) throws {
      try link.send(.videoStarted, ScopedVideoStatus(
        id: request.id, stream: request.stream, ok: retry == nil,
        message: "Fixture access revision changed", retryRevision: retry))
    }
    func stop(_ stream: UInt64) async throws {
      let (raw, body) = try await link.receive()
      precondition(raw == MessageKind.videoStop.rawValue)
      let request = try JSONDecoder().decode(ScopedVideoStop.self, from: body)
      precondition(request.id == "C" && request.stream == stream)
    }
    try publish(1)
    try await wait("initial access") { viewer.access?.revision == 1 }
    for (index, id) in ["A", "B"].enumerated() {
      viewer.watch(window: id)
      try await reply(start(id, revision: 1, stream: UInt64(index + 1)))
    }
    viewer.videoFEC = true
    viewer.watch(window: "C")
    let first = try await start("C", revision: 1, stream: 3)
    viewer.videoFEC = false
    try publish(2)
    try reply(first, retry: 2)
    let retry = try await start("C", revision: 2, stream: 4)
    precondition(retry.fec == true && viewer.watchedCount == 3)
    try reply(retry)
    try reply(first, retry: 2)
    try reply(retry, retry: 2)  // A status replay cannot retire a ready stream.
    viewer.stopWatching(window: "C")
    try await stop(4)

    viewer.watch(window: "C")
    let second = try await start("C", revision: 2, stream: 5)
    try publish(3)
    try reply(second, retry: 3)
    let last = try await start("C", revision: 3, stream: 6)
    try publish(4)
    try reply(last, retry: 4)
    let c = WindowTarget(peerPin: target.id, windowID: "C")
    try await wait("terminal error stays attached to C while A/B are watching") {
      viewer.watchedCount == 2
        && viewer.windowVideoProblems == [c: "Fixture access revision changed"]
    }

    viewer.watch(window: "C")
    let cancelled = try await start("C", revision: 4, stream: 7)
    precondition(viewer.windowVideoProblems[c] == nil)
    viewer.stopWatching(window: "C")
    try await stop(7)
    try publish(5)
    try reply(cancelled, retry: 5)
    try await wait("access after cancellation") { viewer.access?.revision == 5 }
    viewer.watch(window: "C")
    let revoked = try await start("C", revision: 5, stream: 8)
    try publish(6, cGranted: false)
    try reply(revoked, retry: 6)
    try publish(7)
    try await wait("a regrant does not reopen the cancelled target") {
      viewer.access?.revision == 7 && viewer.watchedCount == 2
    }
    viewer.watch(window: "C")
    try await reply(start("C", revision: 7, stream: 9))
    precondition(viewer.watchedCount == 3)
    print("PASS  the third stream retries once with a fresh grant, preserves its failure, and stays stopped after cancellation or revocation")
  }

  private static func checkHEVCPictureClassification() {
    // Metadata headers are synthetic. The test never submits this data to a
    // decoder; it checks which units are classified as format versus picture.
    func unit(_ kind: UInt8) -> Data { Data([0, 0, 0, 1, kind << 1, 1, 0x80]) }
    let parameters = unit(32) + unit(33) + unit(34)
    let key = HEVCBitstream.picture(parameters + unit(19))
    precondition(key.parameterSets.count == 3, "HEVC VPS/SPS/PPS must be recognized")
    precondition(key.nals.count == 1 && key.keyframe, "HEVC IDR must be a keyframe")
    let predicted = HEVCBitstream.picture(parameters + unit(1))
    precondition(predicted.parameterSets.count == 3)
    precondition(predicted.nals.count == 1 && !predicted.keyframe)
    print("PASS  HEVC parameter sets and ordinary IDR/P pictures classified correctly")
  }

  private static func checkCaptureGeometry() {
    func verify(_ points: CGSize, _ scale: CGFloat) -> (Int, Int) {
      guard let pixels = CaptureGeometry.pixelSize(windowPoints: points, backingScale: scale)
      else { preconditionFailure("Missing pixel size for \(points) @\(scale)") }
      precondition(pixels.width % 2 == 0 && pixels.height % 2 == 0)
      precondition(pixels.width >= 2 && pixels.height >= 2)
      precondition(pixels.width <= Int(CaptureGeometry.maxPixels.width))
      precondition(pixels.height <= Int(CaptureGeometry.maxPixels.height))
      let source = Double(points.width / points.height)
      let output = Double(pixels.width) / Double(pixels.height)
      precondition(
        abs(output - source) / source < 0.005,
        "aspect drift for \(points): \(pixels)")
      return pixels
    }
    // A maximized 2560x1344-point window on a 2x display used to become a
    // 2560x1600 frame with a 256 px black bar; it must keep its own aspect.
    let wide = verify(CGSize(width: 2560, height: 1344), 2)
    precondition(wide == (2560, 1344), "2560x1344@2x must stay 2560x1344")
    let full = verify(CGSize(width: 1280, height: 800), 2)
    precondition(full == (2560, 1600))
    let laptop = verify(CGSize(width: 1728, height: 1083), 2)
    precondition(laptop.1 == 1600 && laptop.0 < 2560)
    let hd = verify(CGSize(width: 640, height: 360), 2)
    precondition(hd == (1280, 720))
    let small = verify(CGSize(width: 100, height: 80), 2)
    precondition(small.0 >= 320 && small.1 >= 200)
    _ = verify(CGSize(width: 600, height: 1000), 2)
    let scaled = verify(CGSize(width: 1440, height: 900), 1)
    precondition(scaled == (1440, 900))
    precondition(CaptureGeometry.pixelSize(windowPoints: .zero, backingScale: 2) == nil)
    precondition(
      CaptureGeometry.pixelSize(windowPoints: CGSize(width: -1, height: 10), backingScale: 2)
        == nil)
    precondition(
      CaptureGeometry.pixelSize(windowPoints: CGSize(width: 100, height: 100), backingScale: 0)
        == nil)
    precondition(
      CaptureGeometry.pixelSize(
        windowPoints: CGSize(width: CGFloat.infinity, height: 100), backingScale: 2) == nil)
    print("PASS  capture pixel size preserves window aspect inside the pixel budget")
  }

  @MainActor private static func checkViewerVideoLayout() {
    let visible = CGSize(width: 2560, height: 1409)
    func surface(_ content: CGSize) -> CGSize {
      CGSize(width: content.width, height: content.height - ViewerVideoLayout.headerHeight)
    }
    let first = ViewerVideoLayout.contentSize(
      videoPixels: CGSize(width: 2560, height: 1344), backingScale: 2, visibleFrame: visible)
    let firstSurface = surface(first)
    precondition(abs(firstSurface.width / firstSurface.height - 2560.0 / 1344.0) < 0.001)
    precondition(first.height <= max(280, visible.height * 0.86) + 0.01)
    let huge = ViewerVideoLayout.contentSize(
      videoPixels: CGSize(width: 5120, height: 2880), backingScale: 2, visibleFrame: visible)
    let hugeSurface = surface(huge)
    precondition(abs(hugeSurface.width / hugeSurface.height - 16.0 / 9.0) < 0.001)
    precondition(huge.width <= max(360, visible.width * 0.86) + 0.01)
    precondition(huge.height <= max(280, visible.height * 0.86) + 0.01)
    let small = ViewerVideoLayout.contentSize(
      videoPixels: CGSize(width: 640, height: 360), backingScale: 2, visibleFrame: visible)
    precondition(small == CGSize(width: 320, height: 180 + ViewerVideoLayout.headerHeight))
    precondition(
      ViewerVideoLayout.contentSize(videoPixels: .zero, backingScale: 2, visibleFrame: visible)
        == .zero)
    // Logical points drive sizing, so a 2x source window on a 1x viewer stays 1:1.
    let logical = CGSize(width: 1200, height: 700)
    let manual = ViewerVideoLayout.result(
      logicalPoints: logical, requestedScale: 1, fitFraction: ViewerVideoLayout.manualFitFraction,
      visibleFrame: visible, chromeHeight: 28)
    precondition(
      manual.contentSize == CGSize(width: 1200, height: 700 + ViewerVideoLayout.headerHeight))
    precondition(abs(manual.effectiveScale - 1) < 0.001)
    let auto = ViewerVideoLayout.result(
      logicalPoints: logical, requestedScale: 1, fitFraction: ViewerVideoLayout.autoFitFraction,
      visibleFrame: visible, chromeHeight: 28)
    precondition(auto.contentSize == manual.contentSize)
    precondition(abs(auto.effectiveScale - 1) < 0.001)
    let zoomed = ViewerVideoLayout.result(
      logicalPoints: logical, requestedScale: 1.5,
      fitFraction: ViewerVideoLayout.manualFitFraction,
      visibleFrame: CGSize(width: 1440, height: 900), chromeHeight: 28)
    precondition(zoomed.contentSize.height <= 900 - 28 + 0.01)
    precondition(zoomed.effectiveScale > 1 && zoomed.effectiveScale < 1.5)
    let smallManual = ViewerVideoLayout.result(
      logicalPoints: CGSize(width: 400, height: 300), requestedScale: 1,
      fitFraction: ViewerVideoLayout.manualFitFraction, visibleFrame: visible, chromeHeight: 28)
    precondition(
      smallManual.contentSize == CGSize(width: 400, height: 300 + ViewerVideoLayout.headerHeight))
    precondition(ViewerZoom.automatic.requestedScale == 1)
    precondition(ViewerZoom.custom(1.5).requestedScale == 1.5)
    precondition(ViewerZoom.automatic.isAutomatic && !ViewerZoom.custom(1).isAutomatic)
    precondition(
      ViewerVideoLayout.result(
        logicalPoints: .zero, requestedScale: 1, fitFraction: 1, visibleFrame: visible,
        chromeHeight: 0
      ).contentSize == .zero)
    // Automatic fit leaves a margin on first presentation; manual 100% uses the full frame.
    let large = CGSize(width: 2000, height: 1200)
    let autoClamped = ViewerVideoLayout.result(
      logicalPoints: large, requestedScale: 1, fitFraction: ViewerVideoLayout.autoFitFraction,
      visibleFrame: visible, chromeHeight: 28)
    let manualFull = ViewerVideoLayout.result(
      logicalPoints: large, requestedScale: 1, fitFraction: ViewerVideoLayout.manualFitFraction,
      visibleFrame: visible, chromeHeight: 28)
    precondition(autoClamped.contentSize.height + 28 <= visible.height * 0.86 + 0.01)
    precondition(manualFull.contentSize.height + 28 <= visible.height + 0.01)
    precondition(autoClamped.contentSize.height < manualFull.contentSize.height)
    precondition(autoClamped.effectiveScale < 1 && autoClamped.effectiveScale > 0.9)
    // Dragging a side edge in manual/read-only mode zooms on that axis.
    let horizontal = ViewerVideoLayout.aspectLockedFrame(
      proposed: CGSize(width: 1000, height: 600), current: CGSize(width: 800, height: 600),
      aspect: 1.5, minWidth: 160, minHeight: 192, chromeHeight: 28)
    precondition(abs(horizontal.width - 1000) < 0.01)
    precondition(abs(horizontal.height - (1000 / 1.5 + 28 + 44)) < 0.01)
    let vertical = ViewerVideoLayout.aspectLockedFrame(
      proposed: CGSize(width: 800, height: 700), current: CGSize(width: 800, height: 600),
      aspect: 1.5, minWidth: 160, minHeight: 192, chromeHeight: 28)
    precondition(abs(vertical.height - 700) < 0.01)
    precondition(abs(vertical.width - (700 - 28 - 44) * 1.5) < 0.01)
    let clamped = ViewerVideoLayout.aspectLockedFrame(
      proposed: CGSize(width: 100, height: 600), current: CGSize(width: 800, height: 600),
      aspect: 1.5, minWidth: 160, minHeight: 192, chromeHeight: 28)
    precondition(clamped.height == 192)
    precondition(abs(clamped.width / (clamped.height - 28 - 44) - 1.5) < 0.001)
    precondition(clamped.width >= 160)
    // A minimum width that dominates still grows the height to keep the aspect.
    let widthDominates = ViewerVideoLayout.aspectLockedFrame(
      proposed: CGSize(width: 800, height: 200), current: CGSize(width: 800, height: 600),
      aspect: 1.5, minWidth: 300, minHeight: 192, chromeHeight: 28)
    precondition(widthDominates.width == 300)
    precondition(abs(widthDominates.height - (300 / 1.5 + 28 + 44)) < 0.01)
    // The minimum drag frame and the layout floor agree, so releasing a small
    // drag does not bounce back up, and the width stays at the header minimum.
    let roomy = CGSize(width: 5000, height: 5000)
    for logicalSize in [
      CGSize(width: 1200, height: 700), CGSize(width: 2560, height: 1440),
      CGSize(width: 400, height: 900), CGSize(width: 200, height: 150),
    ] {
      let chrome: CGFloat = 28
      let minimum = ViewerVideoLayout.minimumFrameSize(
        logicalPoints: logicalSize, visibleFrame: roomy, chromeHeight: chrome)
      precondition(minimum.width >= ViewerVideoLayout.minimumSurfaceSize.width - 0.001)
      let minSurface = CGSize(
        width: minimum.width,
        height: minimum.height - chrome - ViewerVideoLayout.headerHeight)
      precondition(minSurface.height >= ViewerVideoLayout.minimumSurfaceSize.height - 0.001)
      precondition(
        abs(minSurface.width / minSurface.height - logicalSize.width / logicalSize.height) < 0.001)
      let scale = minSurface.width / logicalSize.width
      let released = ViewerVideoLayout.result(
        logicalPoints: logicalSize, requestedScale: scale,
        fitFraction: ViewerVideoLayout.manualFitFraction,
        visibleFrame: roomy, chromeHeight: chrome)
      precondition(abs(released.contentSize.width - minimum.width) < 0.01)
      precondition(abs(released.contentSize.height - (minimum.height - chrome)) < 0.01)
      precondition(abs(released.effectiveScale - scale) < 0.001)
      let below = ViewerVideoLayout.result(
        logicalPoints: logicalSize, requestedScale: 0.05,
        fitFraction: ViewerVideoLayout.manualFitFraction,
        visibleFrame: roomy, chromeHeight: chrome)
      precondition(below.contentSize.width >= ViewerVideoLayout.minimumSurfaceSize.width - 0.001)
      precondition(abs(below.effectiveScale - scale) < 0.001)
    }
    // Extreme aspect ratios clamp to the visible area and letterbox the picture
    // inside the minimum surface instead of growing past the screen.
    for (logicalSize, visibleSize) in [
      (CGSize(width: 400, height: 1300), CGSize(width: 1440, height: 850)),
      (CGSize(width: 300, height: 1200), CGSize(width: 1280, height: 775)),
      (CGSize(width: 250, height: 1400), CGSize(width: 2560, height: 1409)),
      (CGSize(width: 2000, height: 150), CGSize(width: 1440, height: 850)),
      (CGSize(width: 1600, height: 130), CGSize(width: 1440, height: 850)),
    ] {
      let chrome: CGFloat = 32
      let layout = ViewerVideoLayout.result(
        logicalPoints: logicalSize, requestedScale: 1,
        fitFraction: ViewerVideoLayout.manualFitFraction,
        visibleFrame: visibleSize, chromeHeight: chrome)
      precondition(layout.contentSize.width <= visibleSize.width + 0.01)
      precondition(layout.contentSize.height + chrome <= visibleSize.height + 0.01)
      precondition(
        layout.contentSize.width >= ViewerVideoLayout.minimumSurfaceSize.width - 0.01)
      precondition(
        layout.contentSize.height - ViewerVideoLayout.headerHeight
          >= ViewerVideoLayout.minimumSurfaceSize.height - 0.01)
      let minimum = ViewerVideoLayout.minimumFrameSize(
        logicalPoints: logicalSize, visibleFrame: visibleSize, chromeHeight: chrome)
      let maximum = ViewerVideoLayout.maximumFrameSize(
        logicalPoints: logicalSize, visibleFrame: visibleSize, chromeHeight: chrome)
      precondition(abs(minimum.width - maximum.width) < 0.01)
      precondition(abs(minimum.height - maximum.height) < 0.01)
      precondition(minimum.width <= visibleSize.width + 0.01)
      precondition(minimum.height <= visibleSize.height + 0.01)
      let dragged = ViewerVideoLayout.dragFrame(
        proposed: CGSize(width: 1, height: 1), current: CGSize(width: 500, height: 500),
        logicalPoints: logicalSize, visibleFrame: visibleSize, chromeHeight: chrome)
      precondition(abs(dragged.width - minimum.width) < 0.01)
      precondition(abs(dragged.height - minimum.height) < 0.01)
      let released = ViewerVideoLayout.result(
        logicalPoints: logicalSize, requestedScale: layout.effectiveScale,
        fitFraction: ViewerVideoLayout.manualFitFraction,
        visibleFrame: visibleSize, chromeHeight: chrome)
      precondition(abs(released.contentSize.width - layout.contentSize.width) < 0.01)
      precondition(abs(released.contentSize.height - layout.contentSize.height) < 0.01)
    }
    // One predicate decides both the drag shape and the release behavior.
    precondition(
      ViewerResizePolicy.resizesRemoteWindow(zoom: .automatic, authorized: true, focused: true))
    precondition(
      !ViewerResizePolicy.resizesRemoteWindow(zoom: .automatic, authorized: true, focused: false))
    precondition(
      !ViewerResizePolicy.resizesRemoteWindow(zoom: .automatic, authorized: false, focused: true))
    precondition(
      !ViewerResizePolicy.resizesRemoteWindow(zoom: .custom(1), authorized: true, focused: true))

    // Real ViewerWindow drag/release/restore behavior (no decoder required).
    _ = NSApplication.shared
    let windowVisible = NSRect(x: 0, y: 0, width: 2200, height: 1450)
    func viewer(
      _ logical: CGSize, zoom: ViewerZoom = .automatic, authorized: Bool, focused: Bool
    ) -> ViewerWindow {
      let window = ViewerWindow(peer: "Fixture", windowTitle: "Window", pin: "pin", selectedAt: 0)
      window.prepareForTesting(
        logical: logical, zoom: zoom, authorized: authorized, focused: focused,
        visibleFrame: windowVisible)
      return window
    }
    // Inspect both reconnect paths without ordering the fixture window on screen.
    let retry = viewer(CGSize(width: 260, height: 140), authorized: false, focused: false)
    func visibleControls(_ view: NSView) -> [NSView] {
      guard !view.isHidden else { return [] }
      return [view] + view.subviews.flatMap { visibleControls($0) }
    }
    var retries = 0
    var ends = 0
    retry.onRetryReconnect = { retries += 1 }
    retry.onEndReconnect = { ends += 1 }
    retry.beginReconnecting()
    for attempt in 0..<2 {
      if attempt == 1 { retry.prepareForReconnect(selectedAt: 1) }
      let controls = visibleControls(retry.window.contentView!)
      let messages = controls.compactMap { ($0 as? NSTextField)?.stringValue }
      precondition(messages.filter { $0.contains("重连") }.count == 1)
      precondition(!messages.contains("连接中…"))
      let buttons = controls.compactMap { $0 as? NSButton }
      precondition(buttons.contains { $0.title == "立即重试" && $0.isEnabled })
      precondition(buttons.contains { $0.title == "结束" && $0.isEnabled })
      precondition(controls.contains { $0 is NSPopUpButton })
      let action = attempt == 0 ? "立即重试" : "结束"
      buttons.first(where: { $0.title == action })?.performClick(nil)
    }
    precondition(retries == 1 && ends == 1)
    retry.close()

    func chrome(_ window: ViewerWindow) -> CGFloat {
      window.window.frame.height
        - window.window.contentRect(forFrameRect: window.window.frame).height
    }
    func content(_ window: ViewerWindow) -> CGSize {
      window.window.contentRect(forFrameRect: window.window.frame).size
    }
    func endLiveResize(_ window: ViewerWindow, frameSize: NSSize) {
      window.window.setFrame(
        NSRect(origin: window.window.frame.origin, size: frameSize), display: false)
      window.windowDidEndLiveResize(
        Notification(name: NSWindow.didEndLiveResizeNotification, object: window.window))
    }
    // Releasing a minimum drag keeps the minimum frame instead of bouncing.
    for logicalSize in [
      CGSize(width: 1200, height: 700), CGSize(width: 2560, height: 1440),
      CGSize(width: 400, height: 900),
    ] {
      let window = viewer(logicalSize, authorized: false, focused: false)
      let dragChrome = chrome(window)
      let minimum = window.windowWillResize(window.window, to: NSSize(width: 1, height: 1))
      endLiveResize(window, frameSize: minimum)
      let after = window.window.frame.size
      precondition(abs(after.width - minimum.width) < 1.01)
      precondition(abs(after.height - minimum.height) < 1.01)
      precondition(after.width >= ViewerVideoLayout.minimumSurfaceSize.width - 1.01)
      let draggedSurface = CGSize(
        width: minimum.width,
        height: minimum.height - dragChrome - ViewerVideoLayout.headerHeight)
      precondition(
        abs(draggedSurface.width / draggedSurface.height - logicalSize.width / logicalSize.height)
          < 0.001)
      precondition(
        abs(window.zoomForTesting.requestedScale - draggedSurface.width / logicalSize.width)
          < 0.001)
      let afterContent = content(window)
      precondition(afterContent.width >= ViewerVideoLayout.minimumSurfaceSize.width - 1.01)
      precondition(
        afterContent.height - ViewerVideoLayout.headerHeight
          >= ViewerVideoLayout.minimumSurfaceSize.height - 1.01)
    }
    // Extreme aspect ratios stay inside the visible area, keep the header
    // width, and keep the same size when dragged smaller or larger.
    for (logicalSize, visibleSize) in [
      (CGSize(width: 400, height: 1300), CGSize(width: 1440, height: 850)),
      (CGSize(width: 300, height: 1200), CGSize(width: 1280, height: 775)),
      (CGSize(width: 250, height: 1400), CGSize(width: 2560, height: 1409)),
      (CGSize(width: 2000, height: 150), CGSize(width: 1440, height: 850)),
      (CGSize(width: 1600, height: 130), CGSize(width: 1440, height: 850)),
    ] {
      let extremeVisible = NSRect(x: 0, y: 0, width: visibleSize.width, height: visibleSize.height)
      let window = ViewerWindow(peer: "Fixture", windowTitle: "Window", pin: "pin", selectedAt: 0)
      window.prepareForTesting(
        logical: logicalSize, zoom: .automatic, authorized: false, focused: false,
        visibleFrame: extremeVisible)
      precondition(window.window.frame.width <= extremeVisible.width + 1.01)
      precondition(window.window.frame.height <= extremeVisible.height + 1.01)
      for proposed in [NSSize(width: 1, height: 1), NSSize(width: 3000, height: 3000)] {
        let allowed = window.windowWillResize(window.window, to: proposed)
        precondition(allowed.width <= extremeVisible.width + 1.01)
        precondition(allowed.height <= extremeVisible.height + 1.01)
        precondition(allowed.width >= ViewerVideoLayout.minimumSurfaceSize.width - 1.01)
        precondition(
          allowed.height - chrome(window) - ViewerVideoLayout.headerHeight
            >= ViewerVideoLayout.minimumSurfaceSize.height - 1.01)
        endLiveResize(window, frameSize: allowed)
        let after = window.window.frame.size
        precondition(abs(after.width - allowed.width) < 1.01)
        precondition(abs(after.height - allowed.height) < 1.01)
        precondition(after.width <= extremeVisible.width + 1.01)
        precondition(after.height <= extremeVisible.height + 1.01)
      }
    }
    // A rejected or revoked resize restores the pre-drag layout, including the
    // first-picture 86% fit, instead of jumping to 100% of the visible frame.
    let restoreViewer = viewer(
      CGSize(width: 2000, height: 1200), zoom: .automatic, authorized: true, focused: true)
    let initialContent = content(restoreViewer)
    let restoreChrome = chrome(restoreViewer)
    let manualFit = ViewerVideoLayout.result(
      logicalPoints: CGSize(width: 2000, height: 1200), requestedScale: 1,
      fitFraction: ViewerVideoLayout.manualFitFraction,
      visibleFrame: windowVisible.size, chromeHeight: restoreChrome)
    precondition(initialContent.width < manualFit.contentSize.width - 1)
    var resizeRequests: [CGSize] = []
    restoreViewer.onResize = { resizeRequests.append($0) }
    let proposed = NSSize(width: 1700, height: 1100)
    let allowed = restoreViewer.windowWillResize(restoreViewer.window, to: proposed)
    precondition(abs(allowed.width - proposed.width) < 0.01)
    precondition(abs(allowed.height - proposed.height) < 0.01)
    endLiveResize(restoreViewer, frameSize: allowed)
    precondition(resizeRequests.count == 1)
    restoreViewer.restorePictureLayout()
    let restored = content(restoreViewer)
    precondition(abs(restored.width - initialContent.width) < 1.01)
    precondition(abs(restored.height - initialContent.height) < 1.01)
    precondition(restored.width < manualFit.contentSize.width - 1)
    // After a later layout at 100%, restore follows that layout instead.
    restoreViewer.updateGeometry(
      SourceVideoGeometry(windowWidth: 2000, windowHeight: 1201, backingScale: 2))
    let fullContent = content(restoreViewer)
    precondition(fullContent.width > initialContent.width + 1)
    var secondRequests: [CGSize] = []
    restoreViewer.onResize = { secondRequests.append($0) }
    let secondAllowed = restoreViewer.windowWillResize(
      restoreViewer.window, to: NSSize(width: 1500, height: 900))
    precondition(abs(secondAllowed.width - 1500) < 0.01)
    precondition(abs(secondAllowed.height - 900) < 0.01)
    endLiveResize(restoreViewer, frameSize: secondAllowed)
    precondition(secondRequests.count == 1)
    restoreViewer.restorePictureLayout()
    let restoredFull = content(restoreViewer)
    precondition(abs(restoredFull.width - fullContent.width) < 1.01)
    precondition(abs(restoredFull.height - fullContent.height) < 1.01)
    // Automatic + authorized resizes the remote window only while focused; an
    // unfocused drag is a local aspect-locked zoom in both will/did callbacks.
    let focusedViewer = viewer(
      CGSize(width: 1200, height: 700), zoom: .automatic, authorized: true, focused: true)
    var focusedRequests: [CGSize] = []
    focusedViewer.onResize = { focusedRequests.append($0) }
    let free = focusedViewer.windowWillResize(
      focusedViewer.window, to: NSSize(width: 900, height: 500))
    precondition(abs(free.width - 900) < 0.01)
    precondition(abs(free.height - 500) < 0.01)
    endLiveResize(focusedViewer, frameSize: free)
    precondition(focusedRequests.count == 1)
    let unfocusedViewer = viewer(
      CGSize(width: 1200, height: 700), zoom: .automatic, authorized: true, focused: false)
    let unfocusedChrome = chrome(unfocusedViewer)
    var unfocusedRequests: [CGSize] = []
    unfocusedViewer.onResize = { unfocusedRequests.append($0) }
    let locked = unfocusedViewer.windowWillResize(
      unfocusedViewer.window,
      to: NSSize(width: 900, height: unfocusedViewer.window.frame.height))
    precondition(abs(locked.width - 900) < 0.01)
    precondition(
      abs(locked.height - (900 * 700 / 1200 + unfocusedChrome + ViewerVideoLayout.headerHeight))
        < 0.01)
    endLiveResize(unfocusedViewer, frameSize: locked)
    precondition(unfocusedRequests.isEmpty)
    precondition(!unfocusedViewer.zoomForTesting.isAutomatic)
    precondition(abs(unfocusedViewer.zoomForTesting.requestedScale - 0.75) < 0.01)
    precondition(
      !ViewerVideoLayout.needsAspectUpdate(
        current: CGSize(width: 2560, height: 1344), next: CGSize(width: 2560, height: 1345)))
    precondition(
      ViewerVideoLayout.needsAspectUpdate(
        current: CGSize(width: 2560, height: 1600), next: CGSize(width: 2560, height: 1344)))
    precondition(
      ViewerVideoLayout.needsAspectUpdate(
        current: .zero, next: CGSize(width: 2560, height: 1344)))
    print("PASS  viewer content size keeps picture aspect with an unscaled header")
  }

  @MainActor private static func checkGestureClassification() {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1200, height: 900),
      styleMask: [.borderless], backing: .buffered, defer: false)
    let surface = VideoSurfaceView(frame: NSRect(x: 0, y: 0, width: 1200, height: 900))
    window.contentView = surface
    var gestures: [(WindowControlAction, CGPoint, CGPoint?, Int)] = []
    surface.onGesture = { action, start, end, count in
      gestures.append((action, start, end, count))
    }
    func mouse(
      _ type: NSEvent.EventType, _ point: CGPoint, clickCount: Int = 1, in owner: NSWindow? = nil
    ) -> NSEvent {
      NSEvent.mouseEvent(
        with: type, location: point, modifierFlags: [], timestamp: 1,
        windowNumber: (owner ?? window).windowNumber, context: nil, eventNumber: 0,
        clickCount: clickCount, pressure: 1)!
    }
    func configure(_ size: CGSize, video: CGSize? = nil) {
      window.setContentSize(size)
      surface.frame = NSRect(origin: .zero, size: size)
      surface.videoSize = video ?? size
    }
    func stroke(
      _ size: CGSize, press: CGPoint, release: CGPoint, clickCount: Int = 1
    ) -> [(WindowControlAction, CGPoint, CGPoint?, Int)] {
      configure(size)
      gestures.removeAll()
      surface.mouseDown(with: mouse(.leftMouseDown, press, clickCount: clickCount))
      precondition(gestures.isEmpty, "mouseDown must not emit a gesture")
      surface.mouseUp(with: mouse(.leftMouseUp, release, clickCount: clickCount))
      return gestures
    }
    func near(_ lhs: CGPoint, _ rhs: CGPoint) -> Bool {
      abs(lhs.x - rhs.x) < 0.0005 && abs(lhs.y - rhs.y) < 0.0005
    }
    for size in [CGSize(width: 400, height: 300), CGSize(width: 720, height: 480),
                 CGSize(width: 1200, height: 900)] {
      let center = CGPoint(x: size.width / 2, y: size.height / 2)
      for delta in [CGPoint(x: 5, y: 0), CGPoint(x: 0, y: 6), CGPoint(x: 4, y: 4)] {
        let click = stroke(
          size, press: center, release: CGPoint(x: center.x + delta.x, y: center.y + delta.y))
        precondition(click.count == 1 && click[0].0 == .click && click[0].2 == nil)
        precondition(near(click[0].1, CGPoint(x: 0.5, y: 0.5)))
      }
      let drag = stroke(size, press: center, release: CGPoint(x: center.x + 7, y: center.y))
      precondition(drag.count == 1 && drag[0].0 == .drag)
      precondition(near(drag[0].1, CGPoint(x: 0.5, y: 0.5)))
      precondition(near(drag[0].2 ?? .zero, CGPoint(x: 0.5 + 7 / size.width, y: 0.5)))
      let diagonal = stroke(
        size, press: center, release: CGPoint(x: center.x + 5, y: center.y + 4))
      precondition(diagonal.count == 1 && diagonal[0].0 == .drag)
    }
    configure(CGSize(width: 1200, height: 900), video: CGSize(width: 1600, height: 900))
    gestures.removeAll()
    let edge = CGPoint(x: 600, y: 114)
    let margin = CGPoint(x: 600, y: 111)
    surface.mouseDown(with: mouse(.leftMouseDown, margin))
    surface.mouseUp(with: mouse(.leftMouseUp, edge))
    surface.mouseDown(with: mouse(.leftMouseDown, edge))
    surface.mouseUp(with: mouse(.leftMouseUp, margin))
    precondition(gestures.isEmpty)
    surface.mouseDown(with: mouse(.leftMouseDown, edge))
    surface.mouseUp(with: mouse(.leftMouseUp, CGPoint(x: 603, y: 116)))
    precondition(gestures.count == 1 && gestures[0].0 == .click)
    precondition(near(gestures[0].1, CGPoint(x: 0.5, y: (787.5 - 114) / 675)))
    // The right/bottom edge is outside the half-open image rect; just inside
    // works, and a release without a press is ignored.
    configure(CGSize(width: 400, height: 300))
    gestures.removeAll()
    surface.mouseDown(with: mouse(.leftMouseDown, CGPoint(x: 399.5, y: 299.5)))
    surface.mouseUp(with: mouse(.leftMouseUp, CGPoint(x: 399.5, y: 299.5)))
    precondition(gestures.count == 1 && gestures[0].0 == .click)
    gestures.removeAll()
    surface.mouseDown(with: mouse(.leftMouseDown, CGPoint(x: 400, y: 150)))
    surface.mouseUp(with: mouse(.leftMouseUp, CGPoint(x: 400, y: 150)))
    precondition(gestures.isEmpty)
    gestures.removeAll()
    surface.mouseUp(with: mouse(.leftMouseUp, CGPoint(x: 200, y: 150)))
    precondition(gestures.isEmpty)
    // A geometry change between press and release drops the gesture.
    gestures.removeAll()
    surface.mouseDown(with: mouse(.leftMouseDown, CGPoint(x: 200, y: 150)))
    surface.videoSize = CGSize(width: 800, height: 600)
    surface.mouseUp(with: mouse(.leftMouseUp, CGPoint(x: 200, y: 150)))
    precondition(gestures.isEmpty)
    // Double clicks keep their click count and still emit once.
    let double = stroke(
      CGSize(width: 400, height: 300), press: CGPoint(x: 200, y: 150),
      release: CGPoint(x: 201, y: 150), clickCount: 2)
    precondition(double.count == 1 && double[0].0 == .click && double[0].3 == 2)
    // Scroll still emits one gesture at the pointer, only inside the picture.
    final class FakeScroll: NSEvent {
      var delta: CGFloat = -10
      var point = NSPoint.zero
      override var scrollingDeltaY: CGFloat { delta }
      override var locationInWindow: NSPoint { point }
    }
    configure(CGSize(width: 1200, height: 900), video: CGSize(width: 1600, height: 900))
    gestures.removeAll()
    let scroll = FakeScroll()
    scroll.point = NSPoint(x: 600, y: 450)
    surface.scrollWheel(with: scroll)
    precondition(gestures.count == 1 && gestures[0].0 == .scrollDown)
    precondition(near(gestures[0].1, CGPoint(x: 0.5, y: 0.5)))
    scroll.point = NSPoint(x: 600, y: 50)
    gestures.removeAll()
    surface.scrollWheel(with: scroll)
    precondition(gestures.isEmpty)
    scroll.point = NSPoint(x: 600, y: 450)
    scroll.delta = 0
    surface.scrollWheel(with: scroll)
    precondition(gestures.isEmpty)
    let viewer = ViewerWindow(peer: "Fixture", windowTitle: "Window", pin: "pin", selectedAt: 0)
    defer { viewer.close() }
    viewer.prepareForTesting(
      logical: CGSize(width: 400, height: 300), zoom: .automatic, authorized: true, focused: true,
      visibleFrame: NSRect(x: 0, y: 0, width: 1400, height: 900))
    let picture = viewer.surfaceForTesting
    picture.frame = CGRect(x: 0, y: 0, width: 400, height: 300)
    picture.videoSize = CGSize(width: 800, height: 600)
    let stats = viewer.statsForTesting
    viewer.showMetricsForTesting(.receiver(enqueuedFPS: nil, firstEnqueueMillis: 125))
    precondition(stats.stringValue == "入队 — fps\n首帧入队 125 ms")
    viewer.showMetricsForTesting(.receiver(enqueuedFPS: 59.9, firstEnqueueMillis: 125))
    precondition(stats.stringValue == "入队 60 fps\n首帧入队 125 ms")
    precondition(stats.toolTip == "入队 60 fps · 点选至首帧入队 125 ms")
    let original = viewer.window.frame
    viewer.window.setContentSize(CGSize(width: 260, height: 200))
    viewer.window.contentView?.layoutSubtreeIfNeeded()
    precondition(!stats.isHidden && stats.frame.height >= 22 && stats.frame.width >= 72)
    viewer.window.setFrame(original, display: false)
    var feedback = ViewerControlFeedback()
    func refresh(_ authorized: Bool = true) {
      viewer.updateControl(ViewerControlState(authorized: authorized, status: feedback.status))
    }
    let blocked = WindowControlResult(
      id: "A", revision: 1, sequence: 7, outcome: .paused, message: "源机上的目标窗口被遮挡")
    precondition(feedback.receive(blocked))
    refresh()
    precondition(!stats.isHidden && viewer.controlLabelForTesting.contains(blocked.message))
    viewer.onPointerDown = {
      feedback.begin(after: 7)
      refresh()
    }
    gestures.removeAll()
    viewer.onGesture = surface.onGesture
    let press = CGPoint(x: 100, y: 75)
    func pointer(_ type: NSEvent.EventType, _ point: CGPoint) -> NSEvent {
      mouse(type, picture.convert(point, to: nil), in: viewer.window)
    }
    picture.mouseDown(with: pointer(.leftMouseDown, press))
    precondition(!stats.isHidden)
    precondition(gestures.isEmpty && viewer.controlLabelForTesting.hasPrefix("可操作"))
    precondition(!feedback.receive(blocked))
    refresh()
    picture.mouseUp(with: pointer(.leftMouseUp, CGPoint(x: 103, y: 79)))
    picture.mouseUp(with: pointer(.leftMouseUp, press))
    precondition(gestures.count == 1 && gestures[0].0 == .click && gestures[0].3 == 1)
    precondition(near(gestures[0].1, CGPoint(x: 0.25, y: 0.75)))
    let target = CGRect(x: -900, y: 80, width: 800, height: 600)
    precondition(CaptureGeometry.pointer(gestures[0].1.x, gestures[0].1.y, in: target)
      == CGPoint(x: -700, y: 530))
    let applied = WindowControlResult(
      id: "A", revision: 1, sequence: 8, outcome: .applied, message: "已投递点击")
    precondition(feedback.receive(applied) && !feedback.receive(blocked))
    refresh()
    precondition(viewer.controlLabelForTesting.hasPrefix("可操作"))
    gestures.removeAll()
    picture.mouseDown(with: pointer(.leftMouseDown, press))
    picture.mouseDragged(with: pointer(.leftMouseDragged, CGPoint(x: 120, y: 75)))
    precondition(gestures.isEmpty)
    picture.mouseUp(with: pointer(.leftMouseUp, press))
    precondition(gestures.count == 1 && gestures[0].0 == .drag)
    gestures.removeAll()
    picture.mouseDown(with: pointer(.leftMouseDown, press))
    refresh(false)
    precondition(viewer.controlLabelForTesting == "只读")
    refresh()
    picture.mouseUp(with: pointer(.leftMouseUp, press))
    precondition(gestures.isEmpty)
    print("PASS  gestures use view points, clear stale receipts on press and cancel on revocation")
    viewer.prepareForReconnect(selectedAt: 1)
    precondition(stats.isHidden && stats.toolTip == nil)
  }

  private static func checkWindowOcclusion() {
    let target = CGWindowID(42)
    let pid: pid_t = 100
    let ownPID: pid_t = 200
    let frame = CGRect(x: 0, y: 0, width: 400, height: 300)
    let point = CGPoint(x: 100, y: 100)
    func row(
      _ id: CGWindowID, _ owner: pid_t, _ rect: CGRect, layer: Int = 0
    ) -> [String: Any] {
      [
        kCGWindowNumber as String: id,
        kCGWindowOwnerPID as String: owner,
        kCGWindowLayer as String: layer,
        kCGWindowBounds as String: rect.dictionaryRepresentation,
      ]
    }
    func top(_ rows: [[String: Any]], at point: CGPoint = point) -> Bool {
      WindowOcclusion.isTop(
        at: point, window: target, pid: pid, ownPID: ownPID, rows: rows)
    }
    precondition(top([row(target, pid, frame)]))
    precondition(WindowControlAction.drag.requiresSourceFocus && WindowControlAction.find.requiresSourceFocus)
    precondition(!WindowControlAction.scrollUp.requiresSourceFocus && !WindowControlAction.scrollDown.requiresSourceFocus)
    // Cover and sibling occupy identical coordinates outside the granted subtree.
    func receiver(
      _ children: [String], at location: CGPoint = point, unreadable: Bool = true
    ) -> ScrollTarget.Match<String> {
      ScrollTarget.locate(
        in: "target", at: location,
        bounds: { $0 == "sidebar" ? CGRect(x: 0, y: 0, width: 10, height: 300) : frame },
        isArea: { ["sidebar", "document", "overlay"].contains($0) },
        children: { node in
          if node == "target" { return children }
          return node == "opaque" && unreadable ? nil : []
        })
    }
    guard case .area("document") = receiver(["sidebar", "document"]),
      case .absent = receiver(["sidebar"]),
      case .ambiguous = receiver(["document", "overlay"]),
      case .unreadable = receiver(["document", "opaque"]),
      case .area("document") = receiver(["document", "opaque"], unreadable: false),
      case .absent = receiver(["document"], at: CGPoint(x: 400, y: 100))
    else { preconditionFailure("Only a complete, point-specific search may identify a scroll area") }
    // A covering window above the target still blocks drag and PID fallback.
    precondition(!top([row(7, 300, frame), row(target, pid, frame)]))
    precondition(!top([row(target, pid, CGRect(x: 500, y: 0, width: 400, height: 300))]))
    // Windows that do not cover the point, Oriel's own windows and non-zero
    // layers do not count as occlusion.
    precondition(
      top([
        row(7, 300, CGRect(x: 500, y: 0, width: 100, height: 100)),
        row(target, pid, frame),
      ]))
    precondition(top([row(8, ownPID, frame), row(target, pid, frame)]))
    precondition(top([row(9, 300, frame, layer: 3), row(target, pid, frame)]))
    // The same window number owned by another process is not the target.
    precondition(!top([row(target, 300, frame)]))
    // A missing window list is treated as occluded.
    precondition(!top([]))
    // The first covering layer-0 window wins; a duplicate target behind another
    // window does not.
    precondition(top([row(target, pid, frame), row(7, 300, frame)]))
    precondition(!top([row(7, 300, frame), row(target, pid, frame)]))
    // Half-open bounds exclude the max edge, matching CGWindowList hit tests.
    precondition(!top([row(target, pid, frame)], at: CGPoint(x: 400, y: 100)))
    precondition(top([row(target, pid, frame)], at: CGPoint(x: 399.5, y: 299.5)))
    print("PASS  covered scrolling selects a unique granted area, drag and PID fallback require visibility")
  }

  @MainActor private static func checkCoveredClick(covered: Bool) {
    final class Panel: NSPanel {
      override var canBecomeKey: Bool { false }
      override var canBecomeMain: Bool { false }
    }
    final class Button: NSButton {
      var hits = 0
      override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
      @objc func countHit() { hits += 1 }
    }
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    app.finishLaunching()
    let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
    let rect = CGRect(x: 200, y: 100, width: 400, height: 300)
    func makePanel() -> (NSPanel, Button) {
      let panel = Panel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel],
                          backing: .buffered, defer: false)
      panel.title = "Oriel test window"
      let button = Button(frame: CGRect(x: 80, y: 60, width: 80, height: 40))
      button.target = button
      button.action = #selector(Button.countHit)
      panel.contentView!.addSubview(button)
      return (panel, button)
    }
    let (a, target) = makePanel()
    let (b, cover) = makePanel()
    let (c, other) = makePanel()
    defer { for panel in [a, b, c] { panel.orderOut(nil) } }
    let height = NSScreen.screens.first!.frame.height
    let frame = CGRect(x: 200, y: height - 400, width: 400, height: 300)
    let point = CGPoint(x: 320, y: height - 180)
    func dispatch(_ useWindowOffset: Bool) {
      for type in [NSEvent.EventType.leftMouseUp, .leftMouseDown] {
        guard let cg = RoutedPointerEvents.mouse(
          type, at: point, window: CGWindowID(a.windowNumber), frame: frame,
          clickCount: 1, pressure: 1, useWindowOffset: useWindowOffset),
          let event = NSEvent(cgEvent: cg) else { preconditionFailure() }
        precondition(event.window === a && event.locationInWindow == CGPoint(x: 120, y: 80))
        // NSButton tracks the matching up in a nested AppKit event loop.
        if type == .leftMouseUp { app.postEvent(event, atStart: true) }
        else { event.window?.sendEvent(event) }
      }
    }
    c.orderBack(nil)
    a.orderFrontRegardless()
    if covered {
      b.order(.above, relativeTo: a.windowNumber)
      precondition(b.isVisible && a.isVisible && b.frame == a.frame)
    }
    final class Wheel: NSView {
      var deltas: [CGFloat] = []
      override func scrollWheel(with event: NSEvent) { deltas.append(event.scrollingDeltaY) }
    }
    let wheels = [a, b, c].map { panel in
      let wheel = Wheel(frame: CGRect(x: 200, y: 140, width: 60, height: 60))
      panel.contentView!.addSubview(wheel)
      return wheel
    }
    let cursor = NSEvent.mouseLocation
    for action in [WindowControlAction.scrollUp, .scrollDown] {
      guard let cg = RoutedPointerEvents.scroll(
        action, at: CGPoint(x: 430, y: height - 270), window: CGWindowID(a.windowNumber),
        frame: frame), let event = NSEvent(cgEvent: cg) else { preconditionFailure() }
      precondition(event.window === a && event.locationInWindow == CGPoint(x: 230, y: 170))
      app.sendEvent(event)
    }
    precondition(wheels[0].deltas == [2, -2] && wheels[1].deltas.isEmpty && wheels[2].deltas.isEmpty)
    dispatch(covered)
    precondition(target.hits == 1 && cover.hits == 0 && other.hits == 0)
    precondition(!app.isActive, "probe app activated")
    precondition(!a.isKeyWindow, "target became key")
    precondition(NSEvent.mouseLocation == cursor, "pointer moved during dispatch")
    precondition(NSWorkspace.shared.frontmostApplication?.processIdentifier == front)
    for type in [NSEvent.EventType.leftMouseDown, .leftMouseDragged, .leftMouseUp] {
      let foreign = RoutedPointerEvents.mouse(
        type, at: point, window: 424242, frame: frame, clickCount: 1, pressure: 1,
        useWindowOffset: false)
      precondition(foreign == nil)
      let local = RoutedPointerEvents.mouse(
        type, at: point, window: CGWindowID(a.windowNumber), frame: frame, clickCount: 1,
        pressure: 1, useWindowOffset: false)
      precondition(local?.location == point)
    }
    let surface = VideoSurfaceView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
    a.contentView = surface
    surface.videoSize = CGSize(width: 1600, height: 800)
    var points: [CGPoint] = []
    surface.onGesture = { action, start, _, _ in
      precondition(action == .click)
      points.append(start)
    }
    func pointer(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) -> NSEvent {
      NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: y), modifierFlags: [],
        timestamp: 1, windowNumber: a.windowNumber, context: nil, eventNumber: 0,
        clickCount: 1, pressure: 1)!
    }
    for (x, y) in [(100.0, 200.0), (200, 150), (50, 20)] {
      surface.mouseDown(with: pointer(.leftMouseDown, x, y))
      surface.mouseUp(with: pointer(.leftMouseUp, x, y))
    }
    precondition(points == [CGPoint(x: 0.25, y: 0.25), CGPoint(x: 0.5, y: 0.5)])
    surface.mouseDown(with: pointer(.leftMouseDown, 200, 150))
    surface.videoSize = CGSize(width: 800, height: 400)
    surface.mouseUp(with: pointer(.leftMouseUp, 200, 150))
    precondition(points.count == 2)
    print("PASS  manual NSPanel covered=\(covered) dispatch hits only A once per click, active=false, post permission=\(CGPreflightPostEventAccess())")
  }

  @MainActor private static func checkAXWindowMatch() {
    func candidate(_ id: CGWindowID?, pid: pid_t = 100) -> AXWindowCandidate {
      AXWindowCandidate(pid: pid, windowID: id)
    }
    func match(_ candidates: [AXWindowCandidate], _ id: CGWindowID = 42) -> Result<Int, Error> {
      Result { try AXWindowMatcher.match(pid: 100, windowID: id, candidates: candidates) }
    }
    // Window titles and sizes cannot break a tie in PID and system number.
    let siblings = [candidate(7), candidate(42, pid: 200), candidate(42)]
    guard case .success(0) = match(siblings, 7),
      case .success(2) = match(siblings),
      case .failure(SharingError.windowMismatch) = match([candidate(42, pid: 200)]),
      case .failure(AXTargetError.missingNumber) = match([candidate(7), candidate(nil)]),
      case .failure(AXTargetError.ambiguous) = match([candidate(nil), candidate(nil)]),
      case .failure(AXTargetError.ambiguous) = match([candidate(42), candidate(42)]),
      case .failure(AXTargetError.empty) = match([])
    else { preconditionFailure("Window resolution must distinguish exact, foreign and ambiguous candidates") }
    var reads: [Bool] = []
    let recovered = Result {
      try AXWindowMatcher.resolve(pid: 100, windowID: 42) { fresh in
        reads.append(fresh)
        if !fresh { throw AXTargetError.invalidElement }
        return [("foreign", candidate(42, pid: 200)), ("new witness", candidate(42))]
      }
    }
    guard case .success("new witness") = recovered, reads == [false, true] else {
      preconditionFailure("An invalid element gets one fresh lookup for the same PID and window")
    }
    for error in [AXTargetError.unreadable, .empty, .invalidElement] {
      reads.removeAll()
      let failure: Result<String, Error> = Result {
        try AXWindowMatcher.resolve(pid: 100, windowID: 42) { fresh in
          reads.append(fresh)
          throw error
        }
      }
      guard case .failure(let delivered) = failure,
        delivered.localizedDescription == error.localizedDescription,
        reads == (error == .invalidElement ? [false, true] : [false])
      else { preconditionFailure("An unreadable, empty or persistently stale list must fail distinctly") }
    }
    precondition(
      SharingError.windowMismatch.localizedDescription
        != SharingError.invalidMessage.localizedDescription)
    // Only actionable controls take AXPress; text and web content use a routed click.
    precondition(AXPressPolicy.isPressable(kAXButtonRole))
    precondition(AXPressPolicy.isPressable(kAXCheckBoxRole))
    precondition(AXPressPolicy.isPressable("AXLink"))
    precondition(AXPressPolicy.isPressable("AXSwitch"))
    precondition(!AXPressPolicy.isPressable(kAXTextFieldRole))
    precondition(!AXPressPolicy.isPressable(kAXTextAreaRole))
    precondition(!AXPressPolicy.isPressable(kAXStaticTextRole))
    precondition(!AXPressPolicy.isPressable("AXWebArea"))
    precondition(!AXPressPolicy.isPressable(nil))
    // Routed pointer events carry the target window number so postToPid
    // reaches the window instead of being discarded by AppKit.
    let routedWindow: CGWindowID = 424242
    let primaryHeight =
      NSScreen.screens.first?.frame.height ?? CGDisplayBounds(CGMainDisplayID()).height
    guard
      let scroll = RoutedPointerEvents.scroll(
        .scrollDown, at: CGPoint(x: 120, y: 80), window: routedWindow,
        frame: CGRect(x: 10, y: 10, width: 500, height: 500))
    else { preconditionFailure("Unable to build a routed scroll event") }
    precondition(
      scroll.getIntegerValueField(RoutedPointerEvents.windowNumberField) == Int64(routedWindow))
    precondition(abs(scroll.location.x - 120) < 0.01 && abs(scroll.location.y - 80) < 0.01)
    let scrollEvent = NSEvent(cgEvent: scroll)
    precondition(scrollEvent?.type == .scrollWheel)
    precondition(scrollEvent?.windowNumber == Int(routedWindow))
    precondition(scrollEvent?.scrollingDeltaY == -2)
    let up = RoutedPointerEvents.scroll(
      .scrollUp, at: CGPoint(x: 120, y: 80), window: routedWindow,
      frame: CGRect(x: 10, y: 10, width: 500, height: 500))
    precondition(up.flatMap { NSEvent(cgEvent: $0) }?.scrollingDeltaY == 2)
    precondition(abs((scrollEvent?.locationInWindow.x ?? 0) - 120) < 0.01)
    precondition(abs((scrollEvent?.locationInWindow.y ?? 0) - (primaryHeight - 80)) < 0.01)
    guard
      let mouse = RoutedPointerEvents.mouse(
        .leftMouseDown, at: CGPoint(x: 120, y: 80), window: routedWindow, frame: CGRect(x: 10, y: 10, width: 500, height: 500), clickCount: 2,
        pressure: 1)
    else { preconditionFailure("Unable to build a routed mouse event") }
    precondition(
      mouse.getIntegerValueField(RoutedPointerEvents.windowNumberField) == Int64(routedWindow))
    precondition(
      mouse.getIntegerValueField(.mouseEventWindowUnderMousePointer) == Int64(routedWindow))
    precondition(
      mouse.getIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent)
        == Int64(routedWindow))
    let mouseEvent = NSEvent(cgEvent: mouse)
    precondition(mouseEvent?.type == .leftMouseDown)
    precondition(mouseEvent?.windowNumber == Int(routedWindow))
    precondition(mouseEvent?.clickCount == 2)
    precondition(abs((mouseEvent?.locationInWindow.x ?? 0) - 120) < 0.01)
    precondition(abs((mouseEvent?.locationInWindow.y ?? 0) - (primaryHeight - 80)) < 0.01)
    let negativeFrame = CGRect(x: -800, y: -200, width: 800, height: 400)
    for (x, y, expected) in [(0.0, 0.0, CGPoint(x: -800, y: -200)),
      (1, 0, CGPoint(x: -1, y: -200)), (0, 1, CGPoint(x: -800, y: 199)),
      (1, 1, CGPoint(x: -1, y: 199)), (0.5, 0.5, CGPoint(x: -400, y: 0))] {
      precondition(CaptureGeometry.pointer(x, y, in: negativeFrame) == expected)
      let routed = RoutedPointerEvents.mouse(
        .leftMouseDown, at: expected, window: routedWindow, frame: negativeFrame, clickCount: 1, pressure: 1)
      precondition(routed?.location == expected)
    }
    let size = negativeFrame.size
    let moved = negativeFrame.offsetBy(dx: 20, dy: 0)
    let oldPoint = CaptureGeometry.pointer(0.5, 0.5, in: negativeFrame)!
    precondition(moved.contains(oldPoint))
    precondition(CaptureGeometry.verifiedFrame(ax: negativeFrame, live: moved, picture: size) == nil)
    let verified = CaptureGeometry.verifiedFrame(ax: moved, live: moved, picture: size)!
    precondition(verified != negativeFrame)
    precondition(CaptureGeometry.pointer(0.5, 0.5, in: verified) == CGPoint(x: -380, y: 0))
    precondition(CaptureGeometry.verifiedFrame(ax: moved, live: moved, picture: .zero) == nil)

    let content = CGRect(origin: .zero, size: size)
    let ticks = mach_absolute_time()
    let stamp = CaptureGeometry.pictureStamp(
      displayTime: ticks, screen: negativeFrame, content: content, expected: size)
    precondition(stamp > 0)
    precondition(CaptureGeometry.pictureStamp(
      displayTime: ticks, screen: nil, content: nil, expected: size) == 0)
    precondition(CaptureGeometry.pictureStamp(
      displayTime: nil, screen: negativeFrame, content: content, expected: size) == 0)
    precondition(CaptureGeometry.pictureStamp(
      displayTime: ticks, screen: negativeFrame, content: content, expected: .init(width: 400, height: 200)) == 0)
    precondition(CaptureGeometry.pictureStamp(
      displayTime: ticks, screen: nil, content: content.offsetBy(dx: 0, dy: 20), expected: size) == 0)
    precondition(CaptureGeometry.pictureStamp(
      displayTime: ticks, screen: nil, content: content, expected: size) == 0)
    precondition(CaptureGeometry.pictureStamp(
      displayTime: ticks, screen: nil, content: CGRect(x: 0, y: 0, width: 400, height: 200),
      expected: size, contentScale: 0.5) == stamp)

    // Only a real window number exercises AppKit's window-relative conversion.
    let owned = NSWindow(contentRect: CGRect(x: 200, y: 100, width: 400, height: 300),
                         styleMask: .borderless, backing: .buffered, defer: false)
    let button = NSButton(frame: CGRect(x: 110, y: 70, width: 20, height: 20))
    owned.contentView!.addSubview(button)
    let target = CGRect(x: 200, y: primaryHeight - 400, width: 400, height: 300)
    for type in [NSEvent.EventType.leftMouseDown, .leftMouseDragged, .leftMouseUp] {
      let event = RoutedPointerEvents.mouse(
        type, at: CGPoint(x: 320, y: primaryHeight - 180), window: CGWindowID(owned.windowNumber),
        frame: target, clickCount: 1, pressure: 1)
      guard let event, let mouse = NSEvent(cgEvent: event) else { preconditionFailure() }
      precondition(mouse.window === owned && mouse.locationInWindow == CGPoint(x: 120, y: 80))
      precondition(owned.contentView?.hitTest(mouse.locationInWindow) === button)
    }
    print("PASS  AX window matching requires a unique verifiable identity")
  }

  private static func checkScopedVideoSendGate() {
    var sent = [String]()
    let old = VideoSendGate()
    let current = VideoSendGate()
    old.send(keyframe: true) { sent.append("A pending") }
    current.send(keyframe: true) { sent.append("B pending") }
    precondition(sent.isEmpty)
    old.close()
    old.open()  // an old synthetic capture finishing cannot reopen a closed gate
    old.send(keyframe: true) { sent.append("A late") }
    current.open()
    current.send(keyframe: false) { sent.append("B running") }
    current.close()
    current.send(keyframe: true) { sent.append("B late") }
    precondition(sent == ["B pending", "B running"])
    print("PASS  closing scope drops synthetic pending and late encoded frames")
  }

  private static func checkScopedVideoSchema() throws {
    let codec = JSONEncoder()
    let decode = JSONDecoder()
    let start = ScopedVideoRequest(id: "Fixture B", revision: 9, stream: 2)
    let startCopy = try decode.decode(ScopedVideoRequest.self, from: codec.encode(start))
    precondition(startCopy == start)
    let status = ScopedVideoStatus(id: start.id, stream: start.stream, ok: true, message: "")
    let statusCopy = try decode.decode(ScopedVideoStatus.self, from: codec.encode(status))
    precondition(statusCopy == status)
    let stale = ScopedVideoStatus(
      id: start.id, stream: start.stream, ok: false, message: "Fixture", retryRevision: 10)
    let staleCopy = try decode.decode(ScopedVideoStatus.self, from: codec.encode(stale))
    precondition(staleCopy == stale && staleCopy.retryRevision == 10)
    let stop = ScopedVideoStop(id: start.id, stream: start.stream)
    let stopCopy = try decode.decode(ScopedVideoStop.self, from: codec.encode(stop))
    precondition(stopCopy == stop)
    let protected = ScopedVideoRequest(id: "Fixture B", revision: 9, stream: 3, fec: true)
    let protectedCopy = try decode.decode(
      ScopedVideoRequest.self, from: codec.encode(protected))
    precondition(protectedCopy == protected && protectedCopy.fec == true)
    // Optional logical geometry travels with start and resize updates; older
    // status messages without it still decode and fall back to frame pixels.
    let geometry = SourceVideoGeometry(windowWidth: 1200, windowHeight: 700, backingScale: 2)
    precondition(geometry.isValid && geometry.logicalSize == CGSize(width: 1200, height: 700))
    precondition(
      !SourceVideoGeometry(windowWidth: 0, windowHeight: 700, backingScale: 2).isValid)
    let withGeometry = ScopedVideoStatus(
      id: start.id, stream: start.stream, ok: true, message: "", geometry: geometry)
    let geometryStatus = try decode.decode(ScopedVideoStatus.self, from: codec.encode(withGeometry))
    precondition(geometryStatus == withGeometry && geometryStatus.geometry == geometry)
    let update = ScopedVideoGeometry(id: start.id, stream: start.stream, geometry: geometry)
    let updateCopy = try decode.decode(ScopedVideoGeometry.self, from: codec.encode(update))
    precondition(updateCopy == update)
    let legacy = try decode.decode(
      ScopedVideoStatus.self,
      from: Data(#"{"id":"Fixture B","stream":2,"ok":true,"message":""}"#.utf8))
    precondition(legacy.geometry == nil && legacy.retryRevision == nil)
    print("PASS  start, status and stop preserve scoped identity, optional FEC and retry revision")
  }

  private static func checkWindowControlSchema() throws {
    let codec = JSONEncoder()
    let decode = JSONDecoder()
    let click = WindowControlEvent(
      id: "A", revision: 9, sequence: 3, action: .click, focused: true, x: 0.25, y: 0.75)
    let clickCopy = try decode.decode(WindowControlEvent.self, from: codec.encode(click))
    precondition(clickCopy == click && clickCopy.clickCount == nil)
    precondition(clickCopy.matchesPicture(since: 100))
    var stamped = click
    stamped.pictureSize = CGSize(width: 800, height: 450)
    stamped.pictureMicros = 100
    let decoded = try decode.decode(WindowControlEvent.self, from: codec.encode(stamped))
    precondition(decoded == stamped && decoded.matchesPicture(since: 99))
    precondition(!decoded.matchesPicture(since: 100) && !decoded.matchesPicture(since: 101))
    stamped.pictureMicros = 0
    precondition(!stamped.matchesPicture(since: 0))
    stamped.pictureMicros = nil
    precondition(!stamped.matchesPicture(since: 0))
    let size = stamped.pictureSize!
    let frame = CGRect(origin: .zero, size: size)
    let before = mach_absolute_time()
    let rebuilt = CaptureGeometry.hostMicros()
    // Encode after the boundary with the original pre-resize displayTime.
    stamped.pictureMicros = CaptureGeometry.pictureStamp(
      displayTime: before, screen: frame, content: frame, expected: size)
    precondition(!stamped.matchesPicture(since: rebuilt))
    let fresh = mach_absolute_time()
    stamped.pictureMicros = CaptureGeometry.pictureStamp(
      displayTime: fresh, screen: frame, content: frame, expected: size)
    precondition(stamped.matchesPicture(since: rebuilt))
    let reconfigured = CaptureGeometry.hostMicros()
    precondition(!stamped.matchesPicture(since: reconfigured))
    stamped.pictureMicros = Int64.max
    precondition(!stamped.matchesPicture(since: reconfigured))
    let doubleClick = WindowControlEvent(
      id: "A", revision: 9, sequence: 5, action: .click, focused: true, x: 0.25, y: 0.75,
      clickCount: 2)
    let doubleCopy = try decode.decode(WindowControlEvent.self, from: codec.encode(doubleClick))
    precondition(doubleCopy == doubleClick && doubleCopy.clickCount == 2)
    let resize = WindowControlEvent(
      id: "A", revision: 9, sequence: 4, action: .resize, focused: true,
      width: 1280, height: 720)
    let resizeCopy = try decode.decode(WindowControlEvent.self, from: codec.encode(resize))
    precondition(resizeCopy == resize && resizeCopy.width == 1280 && resizeCopy.height == 720)
    let result = WindowControlResult(
      id: "A", revision: 9, sequence: 4, outcome: .applied, message: "窗口尺寸已同步",
      width: 1280, height: 720)
    let resultCopy = try decode.decode(WindowControlResult.self, from: codec.encode(result))
    precondition(resultCopy == result)
    let focusPause = WindowControlResult(
      id: "A", revision: 9, sequence: 0, outcome: .paused, message: "只读 · 接收窗口未聚焦")
    precondition(focusPause.isFocusPause && !focusPause.isRealFailure)
    precondition(focusPause.readOnlyDetail == "接收窗口未聚焦")
    let unavailable = WindowControlResult(
      id: "A", revision: 9, sequence: 0, outcome: .unavailable,
      message: "只读 · 无法确认源窗口的辅助功能元素")
    precondition(!unavailable.isFocusPause && unavailable.isRealFailure)
    precondition(unavailable.readOnlyDetail == "无法确认源窗口的辅助功能元素")
    precondition(!result.isFocusPause && !result.isRealFailure)
    print("PASS  control events preserve focus, coordinates, resize and outcomes")
  }

  private static func checkWindowControlGate() {
    var state = WindowControlState()
    func event(
      _ sequence: UInt64, _ action: WindowControlAction, focused: Bool
    ) -> WindowControlEvent {
      WindowControlEvent(
        id: "A", revision: 1, sequence: sequence, action: action, focused: focused,
        x: action == .click ? 0.5 : nil, y: action == .click ? 0.5 : nil)
    }
    precondition(state.accept(event(1, .focus, focused: true)) == nil)
    precondition(state.focused)
    precondition(state.accept(event(2, .click, focused: true)) == nil)
    precondition(state.accept(event(2, .click, focused: true))?.outcome == .denied)
    precondition(state.accept(event(3, .click, focused: false))?.outcome == .paused)
    precondition(state.accept(event(4, .focus, focused: false)) == nil && !state.focused)
    precondition(state.accept(event(5, .click, focused: true))?.outcome == .paused)
    precondition(state.accept(event(6, .focus, focused: true)) == nil && state.focused)
    precondition(state.accept(event(7, .click, focused: true)) == nil)
    state.reset()
    precondition(!state.focused && state.accept(event(1, .focus, focused: true)) == nil)
    // Control stays valid from its grant revision until revoked; unrelated
    // access bumps must not drop it, but older grants and missing grants do.
    precondition(ControlEventPolicy.accepts(revision: 5, grantRevision: 5))
    precondition(ControlEventPolicy.accepts(revision: 6, grantRevision: 5))
    precondition(!ControlEventPolicy.accepts(revision: 4, grantRevision: 5))
    precondition(!ControlEventPolicy.accepts(revision: 5, grantRevision: nil))
    precondition(ControlResultPolicy.accepts(revision: 7, grantRevision: 5, authorized: true))
    precondition(!ControlResultPolicy.accepts(revision: 4, grantRevision: 5, authorized: true))
    precondition(ControlResultPolicy.accepts(revision: 4, grantRevision: nil, authorized: false))
    let focusPaused = WindowControlResult(
      id: "A", revision: 5, sequence: 2, outcome: .paused, message: "只读 · 接收窗口未聚焦")
    precondition(
      ControlResultPolicy.needsFocusResync(
        focusPaused, viewerFocused: true, authorized: true, lastFocusSent: nil))
    precondition(
      ControlResultPolicy.needsFocusResync(
        focusPaused, viewerFocused: true, authorized: true, lastFocusSent: false))
    precondition(
      !ControlResultPolicy.needsFocusResync(
        focusPaused, viewerFocused: true, authorized: true, lastFocusSent: true))
    precondition(
      !ControlResultPolicy.needsFocusResync(
        focusPaused, viewerFocused: false, authorized: true, lastFocusSent: nil))
    precondition(
      !ControlResultPolicy.needsFocusResync(
        focusPaused, viewerFocused: true, authorized: false, lastFocusSent: nil))
    // A new operation supersedes an older receipt, but an older result cannot
    // overwrite a newer one. A non-failure poll must not clear a real failure
    // from the last operation; real availability failures still supersede it.
    let occluded = WindowControlResult(
      id: "A", revision: 5, sequence: 3, outcome: .paused,
      message: "源机上的目标窗口被遮挡")
    let pollAvailable = WindowControlResult(
      id: "A", revision: 5, sequence: 0, outcome: .applied, message: "可操作")
    let pollHidden = WindowControlResult(
      id: "A", revision: 5, sequence: 0, outcome: .paused, message: "源窗口已隐藏")
    let pollFocus = WindowControlResult(
      id: "A", revision: 5, sequence: 0, outcome: .paused,
      message: "只读 · 接收窗口未聚焦")
    let click = WindowControlResult(
      id: "A", revision: 5, sequence: 4, outcome: .applied, message: "已投递点击")
    var feedback = ViewerControlFeedback()
    precondition(feedback.receive(pollAvailable))
    precondition(feedback.receive(occluded))
    precondition(!feedback.receive(pollAvailable) && !feedback.receive(pollFocus))
    precondition(feedback.status == occluded)
    feedback.begin(after: 3)
    precondition(feedback.status == nil && !feedback.receive(occluded))
    precondition(feedback.receive(click) && !feedback.receive(occluded))
    precondition(feedback.status == click)
    precondition(feedback.receive(pollHidden))
    feedback.begin(after: 4)
    precondition(feedback.status == pollHidden && !feedback.receive(occluded))
    precondition(feedback.receive(pollAvailable))
    precondition(feedback.status == pollAvailable && !feedback.receive(occluded))
    print("PASS  control events reject replays and stay read-only without receiver focus")
  }

  private static func checkReconnectBackoff() {
    var backoff = ReconnectBackoff()
    precondition((1...7).map { _ in backoff.next() } == [250, 500, 1000, 2000, 4000, 5000, 5000])
    backoff.reset()
    precondition(backoff.next() == 250)
    print("PASS  reconnect backoff grows to five seconds and resets after a stable session")
  }

  @MainActor private static func checkDialAddresses() async throws {
    let sourceStore = try DeviceStore(data: nil) { _ in }
    let viewerStore = try DeviceStore(data: nil) { _ in }
    let listener = try await LocalTransport(
      identity: sourceStore.saved.identity, address: "[::1]:0")
    defer { listener.stop() }
    let dialer = try await LocalTransport(identity: viewerStore.saved.identity, address: "[::1]:0")
    defer { dialer.stop() }
    // A bound UDP socket on loopback that never answers is a deterministic
    // black hole: serial dialling waits the full 5 s handshake timeout here,
    // while a staggered dial reaches the listener on the next candidate.
    let blackhole = socket(AF_INET6, SOCK_DGRAM, 0)
    precondition(blackhole >= 0)
    defer { close(blackhole) }
    var bindAddress = sockaddr_in6()
    bindAddress.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
    bindAddress.sin6_family = sa_family_t(AF_INET6)
    bindAddress.sin6_addr = in6addr_loopback
    bindAddress.sin6_port = 0
    let bound = withUnsafePointer(to: &bindAddress) { pointer in
      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
        bind(blackhole, address, socklen_t(MemoryLayout<sockaddr_in6>.size))
      }
    }
    precondition(bound == 0)
    var local = sockaddr_in6()
    var length = socklen_t(MemoryLayout<sockaddr_in6>.size)
    let named = withUnsafeMutablePointer(to: &local) { pointer in
      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
        getsockname(blackhole, address, &length)
      }
    }
    precondition(named == 0)
    let deadPort = UInt16(bigEndian: local.sin6_port)
    let target = try DiscoveredMac(
      name: "Synthetic multi-address source",
      certificate: sourceStore.saved.identity.certificate,
      addresses: [
        "[::1]:\(deadPort)",
        "[::1]:\(listener.port)",
      ])
    async let accepted = listener.accept()
    let started = ContinuousClock.now
    let viewer = try await dialer.connect(to: target)
    defer { viewer.close() }
    let elapsed = ContinuousClock.now - started
    precondition(elapsed < .seconds(2), "dial waited for unreachable addresses: \(elapsed)")
    try viewer.send(
      .hello, Hello(name: "Synthetic viewer", purpose: .resume, features: .supported))
    let source = try await accepted
    defer { source.close() }
    let (hello, _) = try await source.receive()
    precondition(hello == MessageKind.hello.rawValue)
    print("PASS  dial races unreachable addresses and returns the reachable session")
  }

  @MainActor private static func checkSourceInventory() async throws {
    let sourceStore = try DeviceStore(data: nil) { _ in }
    let viewerStore = try DeviceStore(data: nil) { _ in }
    let listener = try await LocalTransport(
      identity: sourceStore.saved.identity, address: "[::1]:0")
    defer { listener.stop() }
    let dialer = try await LocalTransport(identity: viewerStore.saved.identity, address: "[::1]:0")
    defer { dialer.stop() }
    let target = try DiscoveredMac(
      name: "Synthetic inventory source",
      certificate: sourceStore.saved.identity.certificate,
      addresses: ["[::1]:\(listener.port)"])
    async let accepted = listener.accept()
    let viewer = try await dialer.connect(to: target)
    defer { viewer.close() }
    try viewer.send(
      .hello, Hello(name: "Synthetic viewer", purpose: .resume, features: .supported))
    let source = try await accepted
    defer { source.close() }
    let (hello, _) = try await source.receive()
    precondition(hello == MessageKind.hello.rawValue)
    try sourceStore.update {
      $0[source.peerPin] = PeerTrust(
        name: "Synthetic viewer", approvedViewer: true, allowedWindows: ["A"])
    }
    let decoder = JSONDecoder()
    func nextSnapshot() async throws -> AccessSnapshot {
      let (raw, body) = try await viewer.receive()
      precondition(raw == MessageKind.access.rawValue)
      return try decoder.decode(AccessSnapshot.self, from: body)
    }

    // A slow enumeration must send liveness snapshots with rising revisions
    // while inventoryReady stays false, then a ready snapshot.
    let slow = FixtureStallingWindows()
    slow.delay = .milliseconds(2200)
    let slowSession = SourceSession(
      channel: source, features: .supported, store: sourceStore, source: slow
    ) { error in preconditionFailure("Unexpected slow inventory failure: \(error)") }
    defer { slowSession.stop() }
    try slowSession.start()
    let initial = try await nextSnapshot()
    precondition(initial.inventoryReady == false && initial.windows.isEmpty)
    var sawHeartbeat = false
    var previous = initial
    while true {
      let next = try await nextSnapshot()
      precondition(next.revision > previous.revision)
      previous = next
      if next.inventoryReady == true {
        precondition(next.windows.map(\.window.id) == ["A"])
        break
      }
      precondition(next.inventoryReady == false)
      sawHeartbeat = true
    }
    precondition(sawHeartbeat, "slow enumeration must send liveness snapshots")
    slowSession.stop()

    // Persistent enumeration failures must not leave inventoryReady false
    // forever; the last known list is reported ready with the error.
    let failing = FixtureStallingWindows()
    failing.failuresBeforeSuccess = 100
    let failingSession = SourceSession(
      channel: source, features: .supported, store: sourceStore, source: failing
    ) { error in preconditionFailure("Unexpected failing inventory failure: \(error)") }
    defer { failingSession.stop() }
    let started = ContinuousClock.now
    try failingSession.start()
    while true {
      let next = try await nextSnapshot()
      if next.inventoryReady == true {
        precondition(next.inventoryError?.isEmpty == false,
                     "persistent enumeration failure must surface its error")
        break
      }
    }
    precondition(failing.enumerations >= 5)
    precondition(ContinuousClock.now - started < .seconds(8))
    print("PASS  source inventory heartbeats extend reconnect wait and failures settle")
  }

  private static func checkVideoStreamQuota() {
    let gib = UInt64(1 << 30)
    precondition(VideoStreamQuota(physicalMemory: 4 * gib).maxStreams == 4)
    precondition(VideoStreamQuota(physicalMemory: 8 * gib).maxStreams == 8)
    let large = VideoStreamQuota(physicalMemory: 16 * gib)
    precondition(large.maxStreams == 12)
    precondition(large.effectiveQuality(requested: .auto, active: 1) == .auto)
    precondition(large.effectiveQuality(requested: .smooth, active: 2) == .smooth)
    precondition(large.effectiveQuality(requested: .auto, active: 3) == .balanced)
    precondition(large.effectiveQuality(requested: .smooth, active: 5) == .balanced)
    precondition(large.effectiveQuality(requested: .balanced, active: 6) == .still)
    precondition(large.effectiveQuality(requested: .still, active: 10) == .still)
    precondition(large.canAdd(active: 11) && !large.canAdd(active: 12))
    print("PASS  stream quota caps concurrency and steps quality down before rejection")
  }

  @MainActor private static func checkWindowControlLoopback() async throws {
    let sourceStore = try DeviceStore(data: nil) { _ in }
    let viewerStore = try DeviceStore(data: nil) { _ in }
    let listener = try await LocalTransport(identity: sourceStore.saved.identity, address: "[::1]:0")
    defer { listener.stop() }
    let dialer = try await LocalTransport(identity: viewerStore.saved.identity, address: "[::1]:0")
    defer { dialer.stop() }
    let target = try DiscoveredMac(
      name: "Synthetic control source", certificate: sourceStore.saved.identity.certificate,
      addresses: ["[::1]:\(listener.port)"])
    async let accepted = listener.accept()
    let viewer = try await dialer.connect(to: target)
    defer { viewer.close() }
    try viewer.send(
      .hello, Hello(name: "Synthetic viewer", purpose: .resume,
                    features: [.scopedWindowVideo, .windowControl]))
    let source = try await accepted
    defer { source.close() }
    let (hello, _) = try await source.receive()
    precondition(hello == MessageKind.hello.rawValue)
    try sourceStore.update {
      $0[source.peerPin] = PeerTrust(
        name: "Synthetic viewer", approvedViewer: true, allowedWindows: ["A"])
    }
    let windows = FixtureControlWindows()
    let session = SourceSession(
      channel: source, features: [.scopedWindowVideo, .windowControl, .controlRequests],
      store: sourceStore, source: windows
    ) { error in preconditionFailure("Unexpected control source failure: \(error)") }
    session.startsControlPolling = false
    defer { session.stop() }
    try session.start()
    for _ in 0..<2 {
      let (raw, _) = try await viewer.receive()
      precondition(raw == MessageKind.access.rawValue)
    }
    guard let initial = session.access else { preconditionFailure("Missing control access") }
    try session.receive(.controlRequest, request: .init(id: "A", revision: initial.revision))
    let (requestRaw, _) = try await viewer.receive()
    precondition(requestRaw == MessageKind.access.rawValue)
    session.allowControl("A", allow: true)
    let (grantRaw, _) = try await viewer.receive()
    precondition(grantRaw == MessageKind.access.rawValue)
    guard let access = session.access, access.windows.first?.control == true else {
      preconditionFailure("Missing granted control access")
    }
    let precedingStreamStamp = CaptureGeometry.hostMicros()
    session.activateControlForTesting(
      ScopedVideoRequest(id: "A", revision: access.revision, stream: 1))
    let encoder = JSONEncoder()
    let decoder = JSONDecoder()
    var statuses: [WindowControlResult] = []
    func send(_ event: WindowControlEvent) async throws -> WindowControlResult {
      try await session.receiveControl(
        event.action == .resize ? .resize : .input, body: encoder.encode(event))
      while true {
        let (raw, body) = try await viewer.receive()
        if raw == MessageKind.controlStatus.rawValue {
          statuses.append(try decoder.decode(WindowControlResult.self, from: body))
          continue
        }
        precondition(raw == MessageKind.operationResult.rawValue)
        return try decoder.decode(WindowControlResult.self, from: body)
      }
    }
    var sequence: UInt64 = 0
    func event(
      _ action: WindowControlAction, id: String = "A", focused: Bool = true,
      x: Double? = nil, y: Double? = nil, width: Double? = nil, height: Double? = nil,
      clickCount: Int? = nil, revision: UInt64? = nil
    ) -> WindowControlEvent {
      sequence += 1
      return WindowControlEvent(
        id: id, revision: revision ?? access.revision, sequence: sequence, action: action,
        focused: focused, x: x, y: y, width: width, height: height, clickCount: clickCount)
    }
    await session.pollControlForTesting()
    let focusResult = try await send(event(.focus))
    precondition(focusResult.outcome == .applied)
    precondition(statuses.count == 1 && statuses[0].isFocusPause)
    statuses.removeAll()
    await session.pollControlForTesting()
    sequence += 1
    let otherWindow = WindowControlEvent(
      id: "B", revision: access.revision, sequence: sequence, action: .click,
      focused: true, x: 0.5, y: 0.5)
    let mismatch = try await send(otherWindow)
    precondition(mismatch.outcome == .denied && windows.events.isEmpty)
    var stale = event(.click, x: 0.5, y: 0.5)
    stale.pictureMicros = 0
    let staleResult = try await send(stale)
    precondition(staleResult.outcome == .paused && windows.events.isEmpty)
    var preceding = event(.click, x: 0.5, y: 0.5)
    preceding.pictureMicros = precedingStreamStamp
    let precedingResult = try await send(preceding)
    precondition(precedingResult.outcome == .paused && windows.events.isEmpty)
    var current = event(.click, x: 0.5, y: 0.5)
    current.pictureMicros = CaptureGeometry.hostMicros()
    let clickResult = try await send(current)
    precondition(clickResult.outcome == .applied)
    let resizeResult = try await send(event(.resize, width: 800, height: 600))
    precondition(resizeResult.outcome == .applied)
    let blurResult = try await send(event(.focus, focused: false))
    precondition(blurResult.outcome == .paused)
    let pausedClick = try await send(event(.click, x: 0.5, y: 0.5))
    precondition(pausedClick.outcome == .paused)
    precondition(windows.events.map(\.action) == [.click, .resize])
    let refocus = try await send(event(.focus))
    precondition(refocus.outcome == .applied)
    let resumedClick = try await send(event(.click, x: 0.5, y: 0.5))
    precondition(resumedClick.outcome == .applied)
    let replay = event(.click, x: 0.5, y: 0.5)
    let firstReplay = try await send(replay)
    precondition(firstReplay.outcome == .applied)
    let secondReplay = try await send(replay)
    precondition(secondReplay.outcome == .denied)
    precondition(windows.events.count == 4)
    // An unrelated access revision bump must not drop a still-granted window.
    let grantRevision = access.revision
    session.allowViewing("B", allow: true)
    let (bumpRaw, bumpBody) = try await viewer.receive()
    precondition(bumpRaw == MessageKind.access.rawValue)
    let bumped = try decoder.decode(AccessSnapshot.self, from: bumpBody)
    precondition(bumped.revision > grantRevision)
    precondition(bumped.windows.contains { $0.id == "A" && $0.control })
    let staleRevisionClick = try await send(event(.click, x: 0.5, y: 0.5, clickCount: 2))
    precondition(staleRevisionClick.outcome == .applied)
    precondition(windows.events.count == 5)
    for action in [WindowControlAction.drag, .scrollUp, .scrollDown] {
      var gesture = event(action, x: 0.25, y: 0.5, revision: bumped.revision)
      if action == .drag { gesture.endX = 0.75; gesture.endY = 0.5 }
      let response = try await send(gesture)
      precondition(response.outcome == .applied)
    }
    precondition(windows.events.suffix(3).map(\.action) == [.drag, .scrollUp, .scrollDown])
    precondition(statuses.isEmpty)
    windows.gestureOutcome = .paused
    windows.gestureMessage = "源机上的目标窗口被遮挡"
    for action in [WindowControlAction.drag, .scrollDown] {
      var gesture = event(action, x: 0.25, y: 0.5)
      if action == .drag { gesture.endX = 0.75; gesture.endY = 0.5 }
      let blocked = try await send(gesture)
      precondition(blocked.isRealFailure && blocked.message == windows.gestureMessage)
      await session.pollControlForTesting()
      precondition(session.controlStatus == blocked)
    }
    windows.gestureOutcome = .applied
    windows.gestureMessage = "已投递点击"
    let nextClick = try await send(event(.click, x: 0.5, y: 0.5))
    precondition(statuses.isEmpty && nextClick.outcome == .applied)
    for _ in 0..<3 { await session.pollControlForTesting() }
    precondition(session.controlStatus == nextClick)
    windows.availability = .paused("源窗口已隐藏")
    await session.pollControlForTesting()
    precondition(session.controlStatus?.message == "源窗口已隐藏")
    windows.availability = .available
    await session.pollControlForTesting()
    await session.pollControlForTesting()
    let settled = try await send(event(.click, x: 0.5, y: 0.5))
    precondition(settled.outcome == .applied && statuses.map(\.message) == ["源窗口已隐藏", "可操作"])
    statuses.removeAll()
    // Suspend a stale poll until after the newer receipt has been delivered.
    windows.availability = .paused("源窗口已隐藏")
    windows.blockAvailability = true
    let pollTask = Task { await session.pollControlForTesting() }
    while !windows.availabilityEntered { await Task.yield() }
    let click = try await send(event(.click, x: 0.5, y: 0.5))
    windows.availability = .available
    windows.releaseAvailability()
    await pollTask.value
    precondition(click.outcome == .applied && session.controlStatus == click)
    let delivered = windows.events.count
    session.activateControlForTesting(.init(id: "B", revision: bumped.revision, stream: 2))
    let bWithoutGrant = try await send(event(.focus, id: "B", revision: bumped.revision))
    precondition(bWithoutGrant.outcome == .denied)
    try session.receive(.controlRequest, request: .init(id: "B", revision: bumped.revision))
    let (bRequest, _) = try await viewer.receive()
    precondition(bRequest == MessageKind.access.rawValue)
    session.allowControl("B", allow: true)
    let (bGrant, _) = try await viewer.receive()
    precondition(bGrant == MessageKind.access.rawValue)
    let bRevision = session.access!.revision
    let bFocus = try await send(event(.focus, id: "B", revision: bRevision))
    precondition(bFocus.outcome == .applied && bFocus.id == "B")
    // Revoking control rejects events created under the previous grant.
    session.allowControl("A", allow: false)
    let (revokeRaw, _) = try await viewer.receive()
    precondition(revokeRaw == MessageKind.access.rawValue)
    let revokedClick = try await send(event(.click, x: 0.5, y: 0.5))
    precondition(revokedClick.outcome == .denied)
    precondition(windows.events.count == delivered && statuses.isEmpty)
    for action in [WindowControlAction.scrollUp, .scrollDown] {
      let response = try await send(event(action, id: "B", x: 0.25, y: 0.5, revision: bRevision))
      precondition(response.outcome == .applied && response.id == "B")
    }
    precondition(windows.events.dropFirst(delivered).map(\.id) == ["B", "B"])
    print("PASS  control loopback keeps diagnostics, rejects stale and revoked input, and scopes same-name grants separately")
  }

  // A granted window whose source cannot match its AX element must keep
  // reporting the real reason (never a focus-derived "可操作"), and revoking
  // control must stop delivery immediately.
  @MainActor private static func checkWindowControlUnavailable() async throws {
    let sourceStore = try DeviceStore(data: nil) { _ in }
    let viewerStore = try DeviceStore(data: nil) { _ in }
    let listener = try await LocalTransport(identity: sourceStore.saved.identity, address: "[::1]:0")
    defer { listener.stop() }
    let dialer = try await LocalTransport(identity: viewerStore.saved.identity, address: "[::1]:0")
    defer { dialer.stop() }
    let target = try DiscoveredMac(
      name: "Synthetic unavailable source", certificate: sourceStore.saved.identity.certificate,
      addresses: ["[::1]:\(listener.port)"])
    async let accepted = listener.accept()
    let viewer = try await dialer.connect(to: target)
    defer { viewer.close() }
    try viewer.send(
      .hello, Hello(name: "Synthetic viewer", purpose: .resume,
                    features: [.scopedWindowVideo, .windowControl]))
    let source = try await accepted
    defer { source.close() }
    let (hello, _) = try await source.receive()
    precondition(hello == MessageKind.hello.rawValue)
    try sourceStore.update {
      $0[source.peerPin] = PeerTrust(
        name: "Synthetic viewer", approvedViewer: true, allowedWindows: ["A"])
    }
    let windows = FixtureUnavailableControlWindows()
    let session = SourceSession(
      channel: source, features: [.scopedWindowVideo, .windowControl, .controlRequests],
      store: sourceStore, source: windows
    ) { error in preconditionFailure("Unexpected unavailable-control failure: \(error)") }
    defer { session.stop() }
    try session.start()
    for _ in 0..<2 {
      let (raw, _) = try await viewer.receive()
      precondition(raw == MessageKind.access.rawValue)
    }
    guard let initial = session.access else { preconditionFailure("Missing unavailable access") }
    try session.receive(.controlRequest, request: .init(id: "A", revision: initial.revision))
    let (requestRaw, _) = try await viewer.receive()
    precondition(requestRaw == MessageKind.access.rawValue)
    session.allowControl("A", allow: true)
    let (grantRaw, _) = try await viewer.receive()
    precondition(grantRaw == MessageKind.access.rawValue)
    guard let access = session.access, access.windows.first?.control == true else {
      preconditionFailure("Missing granted control access")
    }
    session.activateControlForTesting(
      ScopedVideoRequest(id: "A", revision: access.revision, stream: 1))
    let encoder = JSONEncoder()
    let decoder = JSONDecoder()
    var sequence: UInt64 = 0
    func send(_ action: WindowControlAction) async throws -> WindowControlResult {
      sequence += 1
      let event = WindowControlEvent(
        id: "A", revision: access.revision, sequence: sequence, action: action, focused: true,
        x: action == .click ? 0.5 : nil, y: action == .click ? 0.5 : nil)
      try await session.receiveControl(
        action == .resize ? .resize : .input, body: encoder.encode(event))
      while true {
        let (raw, body) = try await viewer.receive()
        if raw == MessageKind.controlStatus.rawValue { continue }
        precondition(raw == MessageKind.operationResult.rawValue)
        return try decoder.decode(WindowControlResult.self, from: body)
      }
    }
    let focus = try await send(.focus)
    precondition(focus.outcome == .unavailable)
    precondition(focus.message == SharingError.windowMismatch.localizedDescription)
    let click = try await send(.click)
    precondition(click.outcome == .unavailable)
    precondition(windows.attempts == 1)
    session.allowControl("A", allow: false)
    let (revokeRaw, _) = try await viewer.receive()
    precondition(revokeRaw == MessageKind.access.rawValue)
    let revoked = try await send(.click)
    precondition(revoked.outcome == .denied)
    precondition(windows.attempts == 1)

    // A peer that did not negotiate window control cannot create a pending request.
    async let accepted2 = listener.accept()
    let viewer2 = try await dialer.connect(to: target)
    defer { viewer2.close() }
    try viewer2.send(
      .hello, Hello(name: "Synthetic legacy viewer", purpose: .resume,
                    features: [.scopedWindowVideo, .controlRequests]))
    let source2 = try await accepted2
    defer { source2.close() }
    let (hello2, _) = try await source2.receive()
    precondition(hello2 == MessageKind.hello.rawValue)
    try sourceStore.update {
      $0[source2.peerPin] = PeerTrust(
        name: "Synthetic legacy viewer", approvedViewer: true, allowedWindows: ["A"])
    }
    let legacy = SourceSession(
      channel: source2, features: [.scopedWindowVideo, .controlRequests],
      store: sourceStore, source: windows
    ) { error in preconditionFailure("Unexpected legacy-control failure: \(error)") }
    defer { legacy.stop() }
    try legacy.start()
    for _ in 0..<2 {
      let (raw, _) = try await viewer2.receive()
      precondition(raw == MessageKind.access.rawValue)
    }
    guard let legacyAccess = legacy.access else { preconditionFailure("Missing legacy access") }
    try legacy.receive(.controlRequest, request: .init(id: "A", revision: legacyAccess.revision))
    precondition(legacy.access?.windows.first?.controlRequested == false)
    print("PASS  unavailable control keeps its real reason, revokes delivery and ignores legacy requests")
  }
  private static func checkScopedVideoCompatibility() {
    let legacy = SessionFeatures(rawValue: 1 << 10)
    precondition(SessionFeatures.supported.intersection([legacy, .jpegPreview]) == [.jpegPreview],
                 "Legacy continuous video must not be negotiated without a scoped-frame identity")
    precondition(SessionFeatures.scopedWindowVideo.rawValue == 1 << 11)
    precondition(SessionFeatures.windowControl.rawValue == 1 << 12)
    precondition(SessionFeatures.multiWindow.rawValue == 1 << 13)
    precondition(SessionFeatures.videoFEC.rawValue == 1 << 14)
    let capable = SessionFeatures.available(canExcludeChildWindows: true)
    let staticOnly = SessionFeatures.available(canExcludeChildWindows: false)
    precondition(capable.intersection([.scopedWindowVideo, .jpegPreview])
                   == [.scopedWindowVideo, .jpegPreview])
    precondition(capable.contains(.windowControl))
    precondition(capable.contains([.multiWindow, .videoFEC]))
    precondition(staticOnly.intersection([.scopedWindowVideo, .jpegPreview]) == [.jpegPreview])
    precondition(!staticOnly.contains(.windowControl))
    precondition(!staticOnly.contains(.multiWindow))
    precondition(!staticOnly.contains(.videoFEC))
    if #available(macOS 14.2, *) { precondition(SessionFeatures.supported == capable) }
    else { precondition(SessionFeatures.supported == staticOnly) }
    print("PASS  older peers keep static preview; scoped video also requires macOS 14.2+")
  }

  @MainActor private static func checkKeychain() throws {
    let service = "dev.oriel.test.\(UUID().uuidString)"
    let first = try DeviceStore.keychain(service: service)
    let item =
      [
        kSecClass: kSecClassGenericPassword, kSecAttrService: service,
        kSecAttrAccount: "local-device",
      ] as [CFString: Any]
    defer { SecItemDelete(item as CFDictionary) }
    try first.update { $0["fixture-pin"] = PeerTrust(name: "Fixture", approvedViewer: true) }
    let reopened = try DeviceStore.keychain(service: service)
    precondition(reopened.saved.identity.privateKey == first.saved.identity.privateKey)
    precondition(reopened.saved.peers["fixture-pin"]?.approvedViewer == true)
    try reopened.restrict { $0.removeAll() }
    let revoked = try DeviceStore.keychain(service: service)
    precondition(revoked.saved.peers.isEmpty)
    print("PASS  macOS Keychain reloads identity, pin and revocation")
  }
}
