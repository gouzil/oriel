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

@MainActor
private final class FixtureControlWindows: WindowSource {
  var permissions = Permissions(recording: true, accessibility: true)
  private(set) var events: [WindowControlEvent] = []

  func windows() async throws -> [WindowEntry] { [.init(id: "A", title: "Controlled fixture")] }
  func preview(_ id: String) async throws -> Data { Data("Synthetic \(id)".utf8) }
  func capture(_ id: String) async throws -> SCWindow { throw SharingError.unavailable }
  func prepareControl(_ id: String) async throws {}
  func controlAvailability(_ id: String) async -> WindowControlAvailability { .available }
  func performControl(_ event: WindowControlEvent) async -> WindowControlResult {
    events.append(event)
    return WindowControlResult(
      id: event.id, revision: event.revision, sequence: event.sequence,
      outcome: .applied, message: "已执行")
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
    if args.dropFirst() == ["--check-nearby-labels"] {
      checkNearbyLabels()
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
    if args.dropFirst() == ["--check-video-stream-quota"] {
      checkVideoStreamQuota()
      return
    }
    if args.dropFirst() == ["--check-window-control-loopback"] {
      try await checkWindowControlLoopback()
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
    let path = URL(fileURLWithPath: args[1])
    let data = FileManager.default.fileExists(atPath: path.path) ? try Data(contentsOf: path) : nil
    let probe = FixturePersistenceProbe()
    let store = try DeviceStore(data: data) { try probe.save($0, at: path) }
    let source = FixtureWindows()
    let model = SharingModel(name: args[2], store: store, windows: source)
    probe.model = model
    let bonjour = args.contains("--bonjour")
    let discovery = Discovery(type: "_oriel-check._udp.")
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
            mac = try DiscoveredMac(
              name: command["name"] as! String,
              certificate: Data(base64Encoded: command["cert"] as! String)!,
              addresses: [command["address"] as! String])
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
    // update. Report rejection for that request; the next click can retry
    // using the updated access revision.
    session.allowViewing("A", allow: false)
    let (updatedKind, updatedBody) = try await viewer.receive()
    precondition(updatedKind == MessageKind.access.rawValue)
    let updated = try JSONDecoder().decode(AccessSnapshot.self, from: updatedBody)
    let delayed = ScopedVideoRequest(id: "B", revision: access.revision, stream: 3)
    try session.requestVideo(delayed)
    let (rejectedKind, rejectedBody) = try await viewer.receive()
    precondition(rejectedKind == MessageKind.videoStarted.rawValue)
    let rejected = try JSONDecoder().decode(ScopedVideoStatus.self, from: rejectedBody)
    precondition(rejected.stream == delayed.stream && !rejected.ok)
    precondition(windows.captureWindows == ["A", "B"])
    try session.requestVideo(.init(id: "B", revision: updated.revision, stream: 4))
    let (retryKind, retryBody) = try await viewer.receive()
    precondition(retryKind == MessageKind.videoStarted.rawValue)
    let retried = try JSONDecoder().decode(ScopedVideoStatus.self, from: retryBody)
    precondition(retried.stream == 4 && retried.id == "B" && !retried.ok)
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
    let stop = ScopedVideoStop(id: start.id, stream: start.stream)
    let stopCopy = try decode.decode(ScopedVideoStop.self, from: codec.encode(stop))
    precondition(stopCopy == stop)
    let protected = ScopedVideoRequest(id: "Fixture B", revision: 9, stream: 3, fec: true)
    let protectedCopy = try decode.decode(
      ScopedVideoRequest.self, from: codec.encode(protected))
    precondition(protectedCopy == protected && protectedCopy.fec == true)
    print("PASS  start, status and stop preserve scoped identity and optional FEC")
  }

  private static func checkWindowControlSchema() throws {
    let codec = JSONEncoder()
    let decode = JSONDecoder()
    let click = WindowControlEvent(
      id: "A", revision: 9, sequence: 3, action: .click, focused: true, x: 0.25, y: 0.75)
    let clickCopy = try decode.decode(WindowControlEvent.self, from: codec.encode(click))
    precondition(clickCopy == click)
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
    print("PASS  control events reject replays and stay read-only without receiver focus")
  }

  private static func checkReconnectBackoff() {
    var backoff = ReconnectBackoff()
    precondition((1...7).map { _ in backoff.next() } == [250, 500, 1000, 2000, 4000, 5000, 5000])
    backoff.reset()
    precondition(backoff.next() == 250)
    print("PASS  reconnect backoff grows to five seconds and resets after a stable session")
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
    session.activateControlForTesting(
      ScopedVideoRequest(id: "A", revision: access.revision, stream: 1))
    let encoder = JSONEncoder()
    let decoder = JSONDecoder()
    func send(_ event: WindowControlEvent) async throws -> WindowControlResult {
      try await session.receiveControl(
        event.action == .resize ? .resize : .input, body: encoder.encode(event))
      let (raw, body) = try await viewer.receive()
      precondition(raw == MessageKind.operationResult.rawValue)
      return try decoder.decode(WindowControlResult.self, from: body)
    }
    var sequence: UInt64 = 0
    func event(
      _ action: WindowControlAction, focused: Bool = true,
      x: Double? = nil, y: Double? = nil, width: Double? = nil, height: Double? = nil
    ) -> WindowControlEvent {
      sequence += 1
      return WindowControlEvent(
        id: "A", revision: access.revision, sequence: sequence, action: action,
        focused: focused, x: x, y: y, width: width, height: height)
    }
    let focusResult = try await send(event(.focus))
    precondition(focusResult.outcome == .applied)
    let clickResult = try await send(event(.click, x: 0.5, y: 0.5))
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
    print("PASS  control loopback applies click and resize, pauses without focus and rejects replays")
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
