import Combine
import Foundation

enum Phase: Equatable {
  case idle, connecting, hello, comparing, matched, canApprove, offered, committing, paired, closing
  case hosting, viewing
}

enum Side { case source, viewer }

@MainActor
final class SharingModel: ObservableObject {
  let name: String
  let store: DeviceStore
  private let windowSource: WindowSource
  private(set) var transport: LocalTransport?
  private var channel: ControlChannel?
  private var target: DiscoveredMac?
  private var purpose: Purpose?
  private var deadline: Task<Void, Never>?
  private var attempt = UUID()

  @Published private(set) var phase = Phase.idle
  @Published private(set) var side: Side?
  @Published private(set) var peerName = ""
  @Published private(set) var notice = ""
  @Published private(set) var host: SourceSession?
  @Published private(set) var access: AccessSnapshot?
  @Published private(set) var preview: WindowPreview?
  @Published private(set) var operationResult: OperationResult?
  @Published private(set) var watchingTitle: String?
  @Published private(set) var viewerStats: VideoMetrics?
  @Published private(set) var viewerProblem: String?
  @Published var quality = VideoQuality.auto {
    didSet { host?.setVideoQuality(quality) }
  }
  private(set) var features: SessionFeatures = []
  private var requestedPreview: WindowRequest?
  private var viewerWindow: ViewerWindow?
  private var watchingID: String?
  private var receiverStarted = false
  private var videoLink = UUID()
  private var videoScope = ScopedVideoState()
  private var watchingStream: UInt64?
  private var nextStream: UInt64 = 0
  private var pendingKeyframe: ReceivedFrame?
  private var videoDeadline: Task<Void, Never>?

  var isWatching: Bool { watchingTitle != nil }
  var watchingWindow: String? { watchingID }
  var videoStats: VideoMetrics? {
    side == .viewer ? viewerStats : host?.videoStats
  }
  var videoProblem: String? {
    side == .viewer ? viewerProblem : host?.videoProblem
  }

  var code: String { channel?.code ?? "" }
  var endpoints: String { channel?.endpoints ?? "" }
  var peerPin: String? { channel?.peerPin }
  var peers: [String: PeerTrust] { store.saved.peers }

  init(name: String, store: DeviceStore, windows: WindowSource) {
    var serviceName = String(name.prefix(63))
    while serviceName.utf8.count > 63 { serviceName.removeLast() }
    self.name = serviceName.isEmpty ? "Mac" : serviceName
    self.store = store
    self.windowSource = windows
  }

  func start(address: String = "[::]:0") async throws {
    let transport = try await LocalTransport(identity: store.saved.identity, address: address)
    self.transport = transport
    Task {
      do {
        while self.transport === transport {
          let incoming = try await transport.accept()
          guard self.transport === transport, phase == .idle else {
            incoming.close()
            continue
          }
          side = .source
          notice = ""
          attach(incoming)
        }
      } catch {
        if self.transport === transport { reset("监听已结束 · \(error.localizedDescription)") }
      }
    }
  }

  func stop() {
    let previous = transport
    transport = nil
    reset("")
    previous?.stop()
  }

  func connect(_ mac: DiscoveredMac) {
    guard phase == .idle, let transport else { return }
    let purpose: Purpose = peers[mac.id]?.canConnectToSource == true ? .resume : .pair
    self.purpose = purpose
    target = mac
    side = .viewer
    peerName = mac.name
    phase = .connecting
    notice = ""
    let current = attempt
    Task {
      do {
        let link = try await transport.connect(to: mac)
        guard current == attempt else {
          link.close()
          return
        }
        guard link.peerPin == mac.id else {
          link.close()
          throw SharingError.invalidMessage
        }
        attach(link)
        try link.send(
          .hello,
          Hello(
            name: name, purpose: purpose,
            features: purpose == .resume ? .supported : nil))
      } catch {
        if current == attempt { reset("连接失败 · \(error.localizedDescription)") }
      }
    }
  }

  private func attach(_ link: ControlChannel) {
    channel = link
    videoLink = UUID()
    videoScope.replaceConnection(videoLink)
    nextStream = 0
    phase = .hello
    armDeadline(seconds: 8)
    Task {
      do {
        while channel === link {
          let (raw, body) = try await link.receive()
          guard channel === link else { return }
          if let kind = MessageKind(rawValue: raw) {
            do { try receive(kind, body, from: link) } catch {
              reset(error.localizedDescription)
              return
            }
          }
        }
      } catch {
        guard channel === link else { return }
        let resume = phase == .paired && side == .viewer ? target : nil
        let message = phase == .closing ? notice : phase == .paired ? "配对已完成" : "连接已断开"
        reset(message)
        if let resume { connect(resume) }
      }
    }
  }

  private func armDeadline(seconds: Int) {
    deadline?.cancel()
    let current = attempt
    deadline = Task {
      do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
      guard current == attempt else { return }
      if phase == .closing || phase == .paired { reset(notice) } else { end(.expired) }
    }
  }

  private func reset(_ message: String) {
    attempt = UUID()
    deadline?.cancel()
    host?.stop()
    host = nil
    retireViewer(notifySource: false)
    videoScope.replaceConnection(nil)
    channel?.stopVideo()
    receiverStarted = false
    viewerProblem = nil
    access = nil
    preview = nil
    requestedPreview = nil
    operationResult = nil
    features = []
    channel?.close()
    channel = nil
    purpose = nil
    target = nil
    peerName = ""
    side = nil
    notice = message
    phase = .idle
  }

  private func receive(_ kind: MessageKind, _ body: Data, from link: ControlChannel) throws {
    let decoder = JSONDecoder()
    if kind == .end {
      let reason = try decoder.decode(EndReason.self, from: body)
      if reason == .revoked, peers[link.peerPin] != nil {
        try store.restrict { $0.removeValue(forKey: link.peerPin) }
      } else if side == .viewer, purpose == .resume, reason == .needsPairing {
        try forgetOutbound(link.peerPin)
      }
      reset(reason.label)
      return
    }
    if phase == .closing { return }
    switch (side, phase, kind) {
    case (.source, .hello, .hello):
      let hello = try decoder.decode(Hello.self, from: body)
      guard !hello.name.isEmpty, hello.name.utf8.count <= 256 else {
        throw SharingError.invalidMessage
      }
      peerName = String(hello.name.filter { !$0.isNewline }.prefix(60))
      purpose = hello.purpose
      if purpose == .resume && peers[link.peerPin]?.approvedViewer != true {
        end(.needsPairing)
        return
      }
      if purpose == .resume { features = .supported.intersection(hello.features ?? []) }
      try link.send(
        .helloAck,
        Hello(
          name: name, purpose: hello.purpose,
          features: purpose == .resume ? features : nil))
      if purpose == .pair {
        compare()
      } else {
        deadline?.cancel()
        let session = SourceSession(
          channel: link, features: features, store: store, source: windowSource
        ) { [weak self] error in
          if self?.channel === link { self?.reset(error.localizedDescription) }
        }
        session.setVideoQuality(quality)
        host = session
        phase = .hosting
        try session.start()
      }
    case (.viewer, .hello, .helloAck):
      let hello = try decoder.decode(Hello.self, from: body)
      guard hello.purpose == purpose else { throw SharingError.invalidMessage }
      if purpose == .pair {
        compare()
      } else {
        guard peers[link.peerPin]?.canConnectToSource == true else {
          throw SharingError.invalidMessage
        }
        features = .supported.intersection(hello.features ?? [])
        deadline?.cancel()
        phase = .viewing
        startReceiving()
      }
    case (.source, .comparing, .matched):
      phase = .canApprove
    case (.viewer, .matched, .offer):
      try link.send(.commitPair, Empty())
      phase = .committing
    case (.source, .offered, .commitPair):
      try remember(link.peerPin, as: .source)
      try link.send(.paired, Empty())
      phase = .paired
      notice = "配对已完成"
      armDeadline(seconds: 5)
    case (.viewer, .committing, .paired):
      try remember(link.peerPin, as: .viewer)
      try link.send(.receipt, Empty())
      phase = .paired
      notice = "配对已完成"
      armDeadline(seconds: 5)
    case (.source, .paired, .receipt):
      reset("配对已完成")
    case (.source, .hosting, .previewRequest), (.source, .hosting, .controlRequest),
      (.source, .hosting, .input), (.source, .hosting, .resize):
      try host?.receive(kind, request: decoder.decode(WindowRequest.self, from: body))
    case (.source, .hosting, .videoStart):
      guard features.contains(.scopedWindowVideo) else { return }
      try host?.requestVideo(decoder.decode(ScopedVideoRequest.self, from: body))
    case (.source, .hosting, .videoStop):
      guard features.contains(.scopedWindowVideo) else { return }
      host?.requestVideoStop(try decoder.decode(ScopedVideoStop.self, from: body))
    case (.viewer, .viewing, .videoStarted):
      guard features.contains(.scopedWindowVideo) else { return }
      let status = try decoder.decode(ScopedVideoStatus.self, from: body)
      guard status.id == watchingID, status.stream == watchingStream,
            videoScope.acceptStarted(connection: videoLink, stream: status.stream, ok: status.ok)
      else { return }
      if status.ok {
        if let frame = pendingKeyframe {
          pendingKeyframe = nil
          receiveVideo(frame, from: videoLink)
        }
      } else {
        viewerProblem = status.message
        notice = status.message
        retireViewer(notifySource: false)
      }
    case (.viewer, .viewing, .videoStop):
      guard features.contains(.scopedWindowVideo) else { return }
      let stop = try decoder.decode(ScopedVideoStop.self, from: body)
      guard stop.id == watchingID, stop.stream == watchingStream else { return }
      notice = "来源已停止共享"
      retireViewer(notifySource: false)
    case (.viewer, .viewing, .access):
      let next = try decoder.decode(AccessSnapshot.self, from: body)
      guard next.revision > (access?.revision ?? 0) else { throw SharingError.invalidMessage }
      preview = nil
      requestedPreview = nil
      let grants = Set(next.viewableWindows.map(\.id))
      videoScope.replaceGrants(grants)
      if let watchingID, !grants.contains(watchingID) {
        notice = "来源已停止共享"
        retireViewer(notifySource: false)
      }
      access = next
    case (.viewer, .viewing, .preview):
      let item = try decoder.decode(WindowPreview.self, from: body)
      if requestedPreview?.id == item.request.id,
        requestedPreview?.revision == item.request.revision,
        access?.revision == item.request.revision,
        access?.viewableWindows.contains(where: { $0.id == item.request.id }) == true
      {
        preview = item.image.isEmpty ? nil : item
        if item.image.isEmpty { notice = "此窗口暂时无法生成预览" }
      }
    case (.viewer, .viewing, .operationResult):
      operationResult = try decoder.decode(OperationResult.self, from: body)
    default:
      throw SharingError.invalidMessage
    }
  }

  private func compare() {
    phase = .comparing
    armDeadline(seconds: 120)
  }

  func confirmCode() {
    guard side == .viewer, phase == .comparing else { return }
    do {
      try channel?.send(.matched, Empty())
      phase = .matched
    } catch { reset(error.localizedDescription) }
  }

  func approve() {
    guard side == .source, phase == .canApprove else { return }
    do {
      try channel?.send(.offer, Empty())
      phase = .offered
    } catch { reset(error.localizedDescription) }
  }

  private func remember(_ pin: String, as side: Side) throws {
    try store.update { peers in
      var peer = peers[pin] ?? PeerTrust(name: peerName)
      peer.name = peerName
      if side == .source {
        peer.approvedViewer = true
        peer.allowedWindows.removeAll()
      } else {
        peer.canConnectToSource = true
      }
      peers[pin] = peer
    }
  }

  private func forgetOutbound(_ pin: String) throws {
    try store.restrict { peers in
      if peers[pin]?.approvedViewer == true {
        peers[pin]?.canConnectToSource = false
      } else {
        peers.removeValue(forKey: pin)
      }
    }
  }

  func revoke(_ pin: String) {
    if channel?.peerPin == pin {
      // Closing the source session shuts its send gate before potentially
      // blocking on persistence. Keep the control link for the .revoked notice.
      host?.stop()
      host = nil
      retireViewer(notifySource: false)
    }
    do {
      try store.restrict { $0.removeValue(forKey: pin) }
      if channel?.peerPin == pin {
        end(.revoked)
      } else if target?.id == pin {
        reset(EndReason.revoked.label)
      } else {
        notice = EndReason.revoked.label
      }
    } catch { reset(error.localizedDescription) }
  }

  func retrySavingRestrictions() {
    do {
      try store.saveRestrictions()
      notice = "撤权已保存"
    } catch { notice = error.localizedDescription }
  }

  func end(_ reason: EndReason) {
    guard let channel else {
      reset(reason.label)
      return
    }
    host?.stop()
    host = nil
    retireViewer(notifySource: false)
    access = nil
    preview = nil
    requestedPreview = nil
    phase = .closing
    notice = reason.label
    do {
      try channel.send(.end, reason)
      armDeadline(seconds: 2)
    } catch { reset(reason.label) }
  }

  // MARK: - Picture

  private func startReceiving() {
    guard features.contains(.scopedWindowVideo), let channel, !receiverStarted else { return }
    let currentLink = videoLink
    let sink = FrameReceiver { [weak self] frame in
      DispatchQueue.main.async { self?.receiveVideo(frame, from: currentLink) }
    }
    do {
      try channel.startVideo(sink)
      receiverStarted = true
    } catch {
      notice = "无法接收画面 · \(error.localizedDescription)"
    }
  }

  private func canPresent(connection: UUID, stream: UInt64) -> Bool {
    phase == .viewing && watchingStream == stream
      && videoScope.allowsPresentation(connection: connection, stream: stream)
  }

  private func receiveVideo(_ frame: ReceivedFrame, from connection: UUID) {
    guard phase == .viewing, watchingStream == frame.stream,
          videoScope.isCurrent(connection: connection, stream: frame.stream)
    else { return }
    if canPresent(connection: connection, stream: frame.stream) {
      viewerWindow?.receive(frame)
    } else if frame.keyframe {
      // The datagram can arrive before its reliable start status. Keep at most
      // one keyframe; never decode or show until that exact status succeeds.
      pendingKeyframe = frame
    }
  }

  /// Starts watching one granted window. Nothing is presented before approval.
  func watch(window id: String) {
    guard phase == .viewing, features.contains(.scopedWindowVideo),
          receiverStarted, let channel, let access, nextStream < UInt64.max,
          let entry = access.viewableWindows.first(where: { $0.id == id })
    else { return }
    let selectedAt = VideoStatistics.now()
    retireViewer(notifySource: true)
    guard phase == .viewing, self.channel === channel else { return }
    viewerProblem = nil
    viewerStats = nil
    nextStream += 1
    let stream = nextStream
    let connection = videoLink
    guard videoScope.begin(window: id, stream: stream) else { return }
    watchingStream = stream
    watchingID = id
    watchingTitle = "\(entry.window.application) · \(entry.window.windowTitle)"
    let viewer = ViewerWindow(
      peer: peerName, windowTitle: entry.window.windowTitle, pin: peerPin ?? "",
      selectedAt: selectedAt)
    viewer.canPresent = { [weak self] in self?.canPresent(connection: connection, stream: stream) == true }
    viewer.onFirstPicture = { [weak self] in
      guard self?.canPresent(connection: connection, stream: stream) == true else { return }
      self?.videoDeadline?.cancel()
      self?.videoDeadline = nil
    }
    viewer.onStats = { [weak self] metrics in
      DispatchQueue.main.async {
        guard self?.canPresent(connection: connection, stream: stream) == true else { return }
        self?.viewerStats = metrics
      }
    }
    viewer.onClose = { [weak self] in
      guard self?.videoLink == connection, self?.watchingStream == stream else { return }
      self?.retireViewer(notifySource: true)
    }
    viewerWindow = viewer
    viewer.show()
    do {
      try channel.watchVideo(stream: stream)
      try channel.send(.videoStart, ScopedVideoRequest(id: id, revision: access.revision, stream: stream))
      videoDeadline = Task { [weak self] in
        do { try await Task.sleep(for: .seconds(8)) } catch { return }
        guard let self, self.videoLink == connection, self.watchingStream == stream else { return }
        self.notice = "等待窗口画面超时，可重新选择窗口"
        self.viewerProblem = self.notice
        self.retireViewer(notifySource: true)
      }
    } catch {
      viewerProblem = error.localizedDescription
      notice = error.localizedDescription
      retireViewer(notifySource: true)
    }
  }

  func stopWatching() { retireViewer(notifySource: true) }

  private func retireViewer(notifySource: Bool) {
    videoDeadline?.cancel()
    videoDeadline = nil
    let stop = watchingStream.flatMap { stream in
      watchingID.map { ScopedVideoStop(id: $0, stream: stream) }
    }
    if let stop {
      _ = videoScope.acceptStop(connection: videoLink, stream: stop.stream)
      try? channel?.watchVideo(stream: 0)
    }
    watchingStream = nil
    watchingID = nil
    watchingTitle = nil
    pendingKeyframe = nil
    viewerStats = nil
    if let viewer = viewerWindow {
      viewerWindow = nil
      viewer.onClose = nil
      viewer.close()
    }
    guard notifySource, let stop else { return }
    do {
      try channel?.send(.videoStop, stop)
    } catch {
      // No acknowledged stop path remains. Tear down this link and make the
      // source retire the watcher instead of leaving it silently active.
      reset("无法停止观看 · \(error.localizedDescription)")
    }
  }

  func request(_ kind: MessageKind, window: String) {
    guard phase == .viewing, let access, access.viewableWindows.contains(where: { $0.id == window }) else {
      return
    }
    let request = WindowRequest(id: window, revision: access.revision)
    if kind == .input || kind == .resize { operationResult = nil }
    if kind == .previewRequest {
      preview = nil
      requestedPreview = request
    }
    do { try channel?.send(kind, request) } catch { reset(error.localizedDescription) }
  }
}
