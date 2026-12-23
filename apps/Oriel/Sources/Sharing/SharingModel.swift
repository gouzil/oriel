import Combine
import Foundation

enum Phase: Equatable {
  case idle, connecting, hello, comparing, matched, canApprove, offered, committing, paired, closing, reconnecting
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
  @Published private(set) var controlStatus: WindowControlResult?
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
  private var nextControlSequence: UInt64 = 0
  private struct ReconnectContext {
    let target: DiscoveredMac
    let windowID: String?
    let windowTitle: String?
  }
  private var reconnectContext: ReconnectContext?
  private var reconnectTask: Task<Void, Never>?
  private var reconnectStableTask: Task<Void, Never>?
  private var reconnectBackoff = ReconnectBackoff()
  private var reconnectAwaitingAccess = false
  private var reconnectPeerPin: String?
  private(set) var connectionCount = 0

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
          guard self.transport === transport,
            phase == .idle || (phase == .reconnecting && side == .source) else {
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
    connectionCount += 1
    channel = link
    videoLink = UUID()
    videoScope.replaceConnection(videoLink)
    nextStream = 0
    phase = .hello
    armDeadline(seconds: 8)
    startReceiveLoop(link)
  }

  private func startReceiveLoop(_ link: ControlChannel) {
    Task {
      do {
        while channel === link {
          let (raw, body) = try await link.receive()
          guard channel === link else { return }
          if let kind = MessageKind(rawValue: raw) {
            do { try await receive(kind, body, from: link) } catch {
              reset(error.localizedDescription)
              return
            }
          }
        }
      } catch {
        guard channel === link else { return }
        if phase == .closing {
          reset(notice)
          return
        }
        if side == .viewer, phase == .viewing || phase == .hello {
          if reconnectContext == nil {
            beginViewerReconnect()
          } else {
            channel?.stopVideo()
            channel?.close()
            channel = nil
            receiverStarted = false
            pendingKeyframe = nil
            videoScope.replaceConnection(nil)
            phase = .reconnecting
            notice = "连接中断，正在重连…"
            viewerWindow?.beginReconnecting()
            ensureReconnectLoop()
          }
          return
        }
        if side == .source, phase == .hosting {
          beginSourceReconnect(link.peerPin)
          return
        }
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
      if reconnectContext != nil {
        guard phase != .viewing else { return }
        channel?.close()
        channel = nil
        phase = .reconnecting
        ensureReconnectLoop()
        return
      }
      if phase == .closing || phase == .paired { reset(notice) } else { end(.expired) }
    }
  }

  private func reset(_ message: String) {
    attempt = UUID()
    deadline?.cancel()
    reconnectTask?.cancel()
    reconnectTask = nil
    reconnectStableTask?.cancel()
    reconnectStableTask = nil
    reconnectContext = nil
    reconnectAwaitingAccess = false
    reconnectBackoff.reset()
    reconnectPeerPin = nil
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
    controlStatus = nil
    nextControlSequence = 0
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

  private func receive(_ kind: MessageKind, _ body: Data, from link: ControlChannel) async throws {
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
        reconnectPeerPin = nil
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
        if reconnectContext != nil {
          reconnectAwaitingAccess = true
        }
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
    case (.source, .hosting, .previewRequest), (.source, .hosting, .controlRequest):
      try host?.receive(kind, request: decoder.decode(WindowRequest.self, from: body))
    case (.source, .hosting, .input), (.source, .hosting, .resize):
      try await host?.receiveControl(kind, body: body)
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
      notice = stop.reason ?? "来源已停止共享"
      if let reason = stop.reason { viewerProblem = reason }
      retireViewer(notifySource: false)
    case (.viewer, .viewing, .access):
      let next = try decoder.decode(AccessSnapshot.self, from: body)
      guard next.revision > (access?.revision ?? 0) else { throw SharingError.invalidMessage }
      preview = nil
      requestedPreview = nil
      let grants = Set(next.viewableWindows.map(\.id))
      videoScope.replaceGrants(grants)
      if reconnectAwaitingAccess {
        access = next
        if next.inventoryReady == false { return }
        reconnectAwaitingAccess = false
        if let context = reconnectContext, let windowID = context.windowID {
          if features.contains(.scopedWindowVideo),
            let entry = next.viewableWindows.first(where: { $0.id == windowID }) {
            resumeReconnectViewer(entry.window)
          } else {
            failReconnectViewer("原窗口已更换或不再允许查看")
          }
        } else {
          reconnectContext = nil
          notice = ""
          scheduleStableReset()
          if let watchingID,
            let item = next.viewableWindows.first(where: { $0.id == watchingID }) {
            let authorized = item.control && features.contains(.windowControl)
            viewerWindow?.updateControl(authorized: authorized, status: controlStatus)
          }
        }
        return
      }
      if let watchingID, !grants.contains(watchingID) {
        notice = "来源已停止共享"
        retireViewer(notifySource: false)
      }
      access = next
      if let watchingID, let item = next.viewableWindows.first(where: { $0.id == watchingID }) {
        let authorized = item.control && features.contains(.windowControl)
        viewerWindow?.updateControl(authorized: authorized, status: controlStatus)
        if authorized, viewerWindow?.isFocused == true { sendFocus(true) }
        if !authorized { controlStatus = nil }
      }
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
      if features.contains(.windowControl),
        let result = try? decoder.decode(WindowControlResult.self, from: body)
      {
        guard result.id == watchingID, result.revision == access?.revision else { return }
        controlStatus = result
        viewerWindow?.updateControl(authorized: currentControlAuthorized, status: result)
      } else {
        operationResult = try decoder.decode(OperationResult.self, from: body)
      }
    case (.viewer, .viewing, .controlStatus):
      let result = try decoder.decode(WindowControlResult.self, from: body)
      guard result.id == watchingID, result.revision == access?.revision else { return }
      controlStatus = result
      viewerWindow?.updateControl(authorized: currentControlAuthorized, status: result)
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
    controlStatus = nil
    nextControlSequence = 0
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
    viewerWindow = viewer
    configureViewer(viewer, connection: connection, stream: stream)
    viewer.show()
    do {
      try channel.watchVideo(stream: stream)
      try channel.send(.videoStart, ScopedVideoRequest(id: id, revision: access.revision, stream: stream))
      if viewer.isFocused { sendFocus(true) }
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

  private func configureViewer(_ viewer: ViewerWindow, connection: UUID, stream: UInt64) {
    viewer.canPresent = { [weak self] in self?.canPresent(connection: connection, stream: stream) == true }
    viewer.onFirstPicture = { [weak self] in
      guard self?.canPresent(connection: connection, stream: stream) == true else { return }
      self?.videoDeadline?.cancel()
      self?.videoDeadline = nil
      self?.scheduleStableReset()
    }
    viewer.onStats = { [weak self] metrics in
      DispatchQueue.main.async {
        guard self?.canPresent(connection: connection, stream: stream) == true else { return }
        self?.viewerStats = metrics
      }
    }
    viewer.onGesture = { [weak self] action, start, end in
      self?.sendControl(action, start: start, end: end)
    }
    viewer.onResize = { [weak self] size in
      guard self?.viewerWindow?.isFocused == true else { return }
      self?.sendControl(.resize, width: Double(size.width), height: Double(size.height))
    }
    viewer.onFocus = { [weak self] focused in self?.sendFocus(focused) }
    viewer.onRetryReconnect = { [weak self] in self?.retryReconnectNow() }
    viewer.onEndReconnect = { [weak self] in self?.endReconnect() }
    viewer.updateControl(authorized: currentControlAuthorized, status: controlStatus)
    viewer.onClose = { [weak self] in
      guard self?.videoLink == connection, self?.watchingStream == stream else { return }
      self?.retireViewer(notifySource: true)
    }
  }

  func stopWatching() { retireViewer(notifySource: true) }

  private func beginViewerReconnect() {
    guard side == .viewer, let target else {
      reset("连接已断开")
      return
    }
    reconnectContext = ReconnectContext(
      target: target, windowID: watchingID, windowTitle: watchingTitle)
    reconnectAwaitingAccess = false
    reconnectBackoff.reset()
    reconnectStableTask?.cancel()
    reconnectStableTask = nil
    videoDeadline?.cancel()
    videoDeadline = nil
    channel?.stopVideo()
    channel?.close()
    channel = nil
    receiverStarted = false
    pendingKeyframe = nil
    videoScope.replaceConnection(nil)
    watchingStream = nil
    access = nil
    features = []
    controlStatus = nil
    operationResult = nil
    viewerProblem = nil
    viewerStats = nil
    notice = "连接中断，正在重连…"
    phase = .reconnecting
    viewerWindow?.beginReconnecting()
    ensureReconnectLoop()
  }

  private func beginSourceReconnect(_ pin: String) {
    deadline?.cancel()
    reconnectPeerPin = pin
    host?.stop()
    host = nil
    access = nil
    preview = nil
    requestedPreview = nil
    operationResult = nil
    controlStatus = nil
    channel?.stopVideo()
    channel?.close()
    channel = nil
    receiverStarted = false
    features = []
    purpose = nil
    target = nil
    notice = "连接中断 · 等待接收端重连"
    phase = .reconnecting
  }

  private func ensureReconnectLoop() {
    guard reconnectTask == nil, reconnectContext != nil else { return }
    reconnectTask = Task { [weak self] in
      await self?.runReconnectLoop()
    }
  }

  private func runReconnectLoop() async {
    while !Task.isCancelled {
      guard let context = reconnectContext, let transport else {
        reconnectTask = nil
        return
      }
      do {
        let link = try await transport.connect(to: context.target)
        guard link.peerPin == context.target.id else {
          link.close()
          throw SharingError.invalidMessage
        }
        guard !Task.isCancelled, reconnectContext != nil else {
          link.close()
          reconnectTask = nil
          return
        }
        attachReconnect(link)
        purpose = .resume
        try link.send(
          .hello,
          Hello(name: name, purpose: .resume, features: .supported))
        let deadline = ContinuousClock.now + .seconds(8)
        while !Task.isCancelled, reconnectContext != nil, phase == .hello,
          ContinuousClock.now < deadline {
          try? await Task.sleep(for: .milliseconds(100))
        }
        if phase == .viewing {
          reconnectTask = nil
          return
        }
      } catch {
        guard reconnectContext != nil else {
          reconnectTask = nil
          return
        }
      }
      if Task.isCancelled { break }
      let delay = reconnectBackoff.next()
      do {
        try await Task.sleep(for: .milliseconds(delay))
      } catch {
        break
      }
    }
    reconnectTask = nil
  }

  private func attachReconnect(_ link: ControlChannel) {
    connectionCount += 1
    deadline?.cancel()
    channel?.close()
    channel = link
    videoLink = UUID()
    videoScope.replaceConnection(videoLink)
    nextStream = 0
    nextControlSequence = 0
    features = []
    access = nil
    controlStatus = nil
    reconnectAwaitingAccess = false
    phase = .hello
    armDeadline(seconds: 8)
    startReceiveLoop(link)
  }

  private func resumeReconnectViewer(_ entry: WindowEntry) {
    guard let viewer = viewerWindow, let channel, let access, nextStream < UInt64.max else {
      failReconnectViewer("无法恢复原窗口")
      return
    }
    let selectedAt = VideoStatistics.now()
    nextStream += 1
    let stream = nextStream
    let connection = videoLink
    guard videoScope.begin(window: entry.id, stream: stream) else {
      failReconnectViewer("无法恢复原窗口授权")
      return
    }
    reconnectAwaitingAccess = false
    reconnectContext = nil
    viewerProblem = nil
    viewerStats = nil
    controlStatus = nil
    nextControlSequence = 0
    watchingStream = stream
    watchingID = entry.id
    watchingTitle = "\(entry.application) · \(entry.windowTitle)"
    viewer.prepareForReconnect(selectedAt: selectedAt)
    configureViewer(viewer, connection: connection, stream: stream)
    do {
      try channel.watchVideo(stream: stream)
      try channel.send(
        .videoStart,
        ScopedVideoRequest(id: entry.id, revision: access.revision, stream: stream))
      if viewer.isFocused { sendFocus(true) }
      videoDeadline?.cancel()
      videoDeadline = Task { [weak self] in
        do { try await Task.sleep(for: .seconds(8)) } catch { return }
        guard let self, self.videoLink == connection, self.watchingStream == stream else { return }
        self.beginViewerReconnect()
      }
    } catch {
      beginViewerReconnect()
    }
  }

  private func failReconnectViewer(_ message: String) {
    reconnectTask?.cancel()
    reconnectTask = nil
    reconnectStableTask?.cancel()
    reconnectStableTask = nil
    reconnectContext = nil
    reconnectAwaitingAccess = false
    reconnectBackoff.reset()
    notice = message
    viewerProblem = message
    retireViewer(notifySource: false)
    if channel == nil {
      reset(message)
    } else {
      phase = .viewing
    }
  }

  private func scheduleStableReset() {
    reconnectStableTask?.cancel()
    reconnectStableTask = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(5)) } catch { return }
      guard let self, self.phase == .viewing, self.reconnectContext == nil else { return }
      self.reconnectBackoff.reset()
    }
  }

  func retryReconnectNow() {
    guard side == .viewer, reconnectContext != nil else { return }
    reconnectTask?.cancel()
    reconnectTask = nil
    reconnectBackoff.reset()
    channel?.close()
    channel = nil
    phase = .reconnecting
    notice = "正在立即重连…"
    viewerWindow?.beginReconnecting()
    ensureReconnectLoop()
  }

  func endReconnect() {
    let wasSource = side == .source
    if wasSource, let pin = reconnectPeerPin {
      try? store.restrict { $0[pin]?.allowedWindows.removeAll() }
    }
    reset(wasSource ? "已停止共享" : "已结束重连")
  }

  #if ORIEL_TESTING
  func dropLinkForTesting() {
    channel?.close()
  }
  #endif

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
    controlStatus = nil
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

  private var currentControlAuthorized: Bool {
    guard phase == .viewing, features.contains(.windowControl), let id = watchingID,
      access?.viewableWindows.first(where: { $0.id == id })?.control == true
    else { return false }
    return true
  }

  private func sendFocus(_ focused: Bool) {
    guard currentControlAuthorized else { return }
    sendControl(.focus, focused: focused)
  }

  private func sendControl(
    _ action: WindowControlAction, focused: Bool? = nil,
    start: CGPoint? = nil, end: CGPoint? = nil,
    width: Double? = nil, height: Double? = nil
  ) {
    guard currentControlAuthorized, let id = watchingID, let access, let channel else { return }
    let isFocused = focused ?? viewerWindow?.isFocused ?? false
    guard action == .focus || isFocused else { return }
    guard nextControlSequence < UInt64.max else { return }
    nextControlSequence += 1
    let event = WindowControlEvent(
      id: id, revision: access.revision, sequence: nextControlSequence, action: action,
      focused: isFocused, x: start.map { Double($0.x) }, y: start.map { Double($0.y) },
      endX: end.map { Double($0.x) }, endY: end.map { Double($0.y) },
      width: width, height: height)
    do {
      try channel.send(action == .resize ? .resize : .input, event)
    } catch {
      reset("无法发送窗口控制 · \(error.localizedDescription)")
    }
  }
}
