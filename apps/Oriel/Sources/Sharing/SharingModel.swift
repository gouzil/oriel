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
  private var deadlineGeneration = 0
  private var attempt = UUID()

  /// Looks up the latest discovered entry for a pinned device. Wired by
  /// AppState from Discovery so reconnects never dial a frozen address list.
  var peerResolver: ((String) -> DiscoveredMac?)?
  var refreshPeer: ((String) -> Void)?

  @Published private(set) var phase = Phase.idle
  @Published private(set) var side: Side?
  @Published private(set) var peerName = ""
  @Published private(set) var notice = ""
  @Published private(set) var host: SourceSession?
  @Published private(set) var access: AccessSnapshot?
  @Published private(set) var preview: WindowPreview?
  @Published private(set) var operationResult: OperationResult?
  @Published private(set) var watchingTitle: String?
  @Published private(set) var watchedCount = 0
  @Published private(set) var viewerStats: VideoMetrics?
  @Published private(set) var viewerProblem: String?
  @Published private(set) var windowVideoProblems: [WindowTarget: String] = [:]
  @Published private(set) var controlStatus: WindowControlResult?
  @Published var quality = VideoQuality.auto {
    didSet { host?.setVideoQuality(quality) }
  }
  @Published var videoFEC = false
  private(set) var features: SessionFeatures = []
  private var requestedPreview: WindowRequest?
  private var receiverStarted = false
  private var videoLink = UUID()
  private var videoScope = ScopedVideoState(concurrent: true)
  private var nextStream: UInt64 = 0
  private struct WatchedViewer {
    let title: String
    let window: ViewerWindow
    let request: ScopedVideoRequest
    var retriedStart = false
    var restoring = false
    var feedback = ViewerControlFeedback()
    var id: String { request.id }
    var stream: UInt64 { request.stream }
  }
  private var watched: [UInt64: WatchedViewer] = [:]
  private var pendingKeyframes: [UInt64: ReceivedFrame] = [:]
  private var videoDeadlines: [UInt64: Task<Void, Never>] = [:]
  #if ORIEL_TESTING
  var firstFrameTimeout = Duration.seconds(8)
  #else
  private let firstFrameTimeout = Duration.seconds(8)
  #endif
  private var viewerStatsByStream: [UInt64: VideoMetrics] = [:]
  private var nextControlSequence: UInt64 = 0
  // Last focus state sent to the source per stream, and the access revision
  // that granted control. Unrelated access revisions must not drop input.
  private var sentFocus: [UInt64: Bool] = [:]
  private var controlGrantRevisions: [UInt64: UInt64] = [:]
  private var pendingResizeSequences: [UInt64: UInt64] = [:]
  private struct ReconnectContext {
    let id: UUID
    let target: DiscoveredMac
    let windows: [String: String]

    init(id: UUID = UUID(), target: DiscoveredMac, windows: [String: String]) {
      self.id = id
      self.target = target
      self.windows = windows
    }
  }
  private var reconnectContext: ReconnectContext?
  private var reconnectTask: Task<Void, Never>?
  private var reconnectLoopToken = UUID()
  private var reconnectStableTask: Task<Void, Never>?
  private var stableResetGeneration = 0
  private var reconnectBackoff = ReconnectBackoff()
  private var reconnectAwaitingAccess = false
  private var reconnectPeerPin: String?
  private struct ReconnectWindow {
    let title: String
    let window: ViewerWindow
  }
  private var reconnectWindows: [String: ReconnectWindow] = [:]
  private(set) var connectionCount = 0

  var isWatching: Bool { !watched.isEmpty }
  var watchingWindow: String? { watched.values.max(by: { $0.stream < $1.stream })?.id }
  func isWatching(window id: String) -> Bool {
    watched.values.contains { $0.id == id }
  }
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
    guard phase == .idle else { return }
    refreshPeer?(mac.id)
    startConnect(peerResolver?(mac.id) ?? mac, retryOnRefresh: true)
  }

  private func startConnect(_ mac: DiscoveredMac, retryOnRefresh: Bool) {
    guard let transport else { return }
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
        guard current == attempt else { return }
        if retryOnRefresh {
          // A network change can leave the cached Bonjour addresses stale.
          // Give the search triggered above a moment to resolve again.
          try? await Task.sleep(for: .milliseconds(500))
          if current == attempt, let refreshed = peerResolver?(mac.id),
            refreshed.addresses != mac.addresses || refreshed.name != mac.name
          {
            startConnect(refreshed, retryOnRefresh: false)
            return
          }
        }
        if current == attempt { reset("连接失败 · \(error.localizedDescription)") }
      }
    }
  }

  private func attach(_ link: ControlChannel) {
    connectionCount += 1
    channel = link
    videoLink = UUID()
    videoScope.replaceConnection(videoLink)
    receiverStarted = false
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
              guard channel === link else { return }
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
        if side == .viewer, phase == .viewing || phase == .hello,
          purpose == .resume || reconnectContext != nil
        {
          if reconnectContext == nil {
            beginViewerReconnect()
          } else {
            channel?.stopVideo()
            channel?.close()
            channel = nil
            receiverStarted = false
            videoScope.replaceConnection(nil)
            phase = .reconnecting
            notice = "连接中断，正在重连…"
            markReconnectWindowsReconnecting()
            ensureReconnectLoop()
          }
          return
        }
        if side == .source, phase == .hosting {
          beginSourceReconnect(link.peerPin)
          return
        }
        if side == .source, phase == .hello, let pin = reconnectPeerPin {
          // The viewer's retry dropped mid-handshake; keep waiting for it.
          beginSourceReconnect(pin)
          return
        }
        let resume = phase == .paired && side == .viewer ? target : nil
        let message = phase == .closing ? notice : phase == .paired ? "配对已完成" : "连接已断开"
        reset(message)
        if let resume { connect(resume) }
      }
    }
  }

  private func cancelDeadline() {
    deadlineGeneration += 1
    deadline?.cancel()
    deadline = nil
  }

  private func armDeadline(seconds: Int) {
    cancelDeadline()
    let generation = deadlineGeneration
    let current = attempt
    deadline = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
      // Cancellation can land after sleep already resumed; check both the
      // task flag and the generation so a stale timer never touches a newer
      // session or a restored one whose access snapshot was just accepted.
      guard !Task.isCancelled, let self else { return }
      guard self.deadlineGeneration == generation, current == self.attempt else { return }
      if self.phase == .closing { self.reset(self.notice); return }
      if self.reconnectContext != nil {
        guard self.phase == .viewing, self.reconnectAwaitingAccess else { return }
        // The resumed session never sent a ready access snapshot; start over.
        self.channel?.stopVideo()
        self.channel?.close()
        self.channel = nil
        self.receiverStarted = false
        self.videoScope.replaceConnection(nil)
        self.phase = .reconnecting
        self.notice = "连接中断，正在重连…"
        self.markReconnectWindowsReconnecting()
        self.ensureReconnectLoop()
        return
      }
      if self.phase == .paired { self.reset(self.notice); return }
      // Only a session still waiting for its first access snapshot expires.
      if self.phase == .viewing, self.access != nil { return }
      self.end(.expired)
    }
  }

  private func cancelStableReset() {
    stableResetGeneration += 1
    reconnectStableTask?.cancel()
    reconnectStableTask = nil
  }

  private func reset(_ message: String) {
    attempt = UUID()
    cancelDeadline()
    reconnectTask?.cancel()
    reconnectTask = nil
    cancelStableReset()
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
    windowVideoProblems.removeAll()
    access = nil
    preview = nil
    requestedPreview = nil
    operationResult = nil
    controlStatus = nil
    nextControlSequence = 0
    sentFocus.removeAll()
    controlGrantRevisions.removeAll()
    pendingResizeSequences.removeAll()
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
        cancelDeadline()
        reconnectPeerPin = nil
        let session = SourceSession(
          channel: link, features: features, store: store, source: windowSource
        ) { [weak self] error in
          if self?.channel === link { self?.reset(error.localizedDescription) }
        }
        session.setVideoQuality(quality)
        #if ORIEL_TESTING
        session.acceptsSyntheticVideo = syntheticVideoForTesting
        #endif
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
        cancelDeadline()
        phase = .viewing
        startReceiving()
        if reconnectContext != nil {
          reconnectAwaitingAccess = true
        }
        // A resumed session must produce its first access snapshot; otherwise
        // the viewer would sit in .viewing without permissions forever.
        armDeadline(seconds: 8)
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
      guard let session = watched[status.stream], session.id == status.id,
            videoScope.acceptStarted(connection: videoLink, stream: status.stream, ok: status.ok)
      else { return }
      if status.ok {
        if let geometry = status.geometry, geometry.isValid {
          session.window.updateGeometry(geometry)
        }
        if let frame = pendingKeyframes.removeValue(forKey: status.stream) {
          receiveVideo(frame, from: videoLink)
        }
      } else if !retryViewerStart(session, after: status.retryRevision, on: link) {
        recordVideoFailure(status.message, window: session.id)
        stopViewer(stream: session.stream, notifySource: false)
      }
    case (.viewer, .viewing, .videoGeometry):
      let update = try decoder.decode(ScopedVideoGeometry.self, from: body)
      guard let session = watched[update.stream], session.id == update.id,
        update.geometry.isValid else { return }
      session.window.updateGeometry(update.geometry)
    case (.viewer, .viewing, .videoStop):
      guard features.contains(.scopedWindowVideo) else { return }
      let stop = try decoder.decode(ScopedVideoStop.self, from: body)
      guard let session = watched[stop.stream], session.id == stop.id else { return }
      notice = stop.reason ?? "来源已停止共享"
      if let reason = stop.reason { recordVideoFailure(reason, window: session.id) }
      stopViewer(stream: stop.stream, notifySource: false)
    case (.viewer, .viewing, .access):
      let next = try decoder.decode(AccessSnapshot.self, from: body)
      guard next.revision > (access?.revision ?? 0) else { throw SharingError.invalidMessage }
      preview = nil
      requestedPreview = nil
      let grants = Set(next.viewableWindows.map(\.id))
      videoScope.replaceGrants(grants)
      windowVideoProblems = windowVideoProblems.filter {
        $0.key.peerPin == link.peerPin && grants.contains($0.key.windowID)
      }
      if reconnectContext == nil { cancelDeadline() }
      if reconnectAwaitingAccess {
        let contextID = reconnectContext?.id
        access = next
        if next.inventoryReady == false {
          // The source is still enumerating windows. Every progress snapshot
          // extends the wait so a slow enumeration does not tear down a live
          // link and restart the whole handshake.
          armDeadline(seconds: 8)
          return
        }
        reconnectAwaitingAccess = false
        cancelDeadline()
        let restoring = !reconnectWindows.isEmpty
        var resumed = 0
        for windowID in Array(reconnectWindows.keys) {
          guard features.contains(.scopedWindowVideo),
            let entry = next.viewableWindows.first(where: { $0.id == windowID }),
            let item = reconnectWindows.removeValue(forKey: windowID)
          else {
            discardReconnectWindow(windowID)
            continue
          }
          if resumeReconnectViewer(item.window, entry: entry.window) {
            resumed += 1
          } else {
            return
          }
        }
        guard reconnectContext?.id == contextID else { return }
        if restoring && resumed == 0 {
          let reason = next.inventoryError.map { "源机暂时无法读取窗口 · \($0)" }
          failReconnectViewer(reason ?? "原窗口已更换或不再允许查看")
          return
        }
        reconnectContext = nil
        reconnectWindows.removeAll()
        cancelDeadline()
        notice = ""
        scheduleStableReset()
        return
      }
      let removed = watched.filter { !grants.contains($0.value.id) }.map(\.key)
      if !removed.isEmpty {
        notice = "来源已停止共享"
        for stream in removed { stopViewer(stream: stream, notifySource: false) }
      }
      access = next
      for (stream, session) in watched {
        guard let item = next.viewableWindows.first(where: { $0.id == session.id }) else { continue }
        let authorized = item.control && features.contains(.windowControl)
        if authorized != (controlGrantRevisions[stream] != nil) {
          watched[stream]?.feedback = ViewerControlFeedback()
        }
        if authorized {
          if controlGrantRevisions[stream] == nil {
            controlGrantRevisions[stream] = next.revision
          }
        } else {
          controlGrantRevisions.removeValue(forKey: stream)
          sentFocus.removeValue(forKey: stream)
          if pendingResizeSequences.removeValue(forKey: stream) != nil {
            // Revocation can drop the in-flight resize result; restore the
            // picture instead of leaving the window at an unconfirmed size.
            session.window.restorePictureLayout()
          }
        }
        session.window.updateControl(viewerControlState(for: stream))
        if authorized, session.window.isFocused { sendFocus(true, stream: stream) }
      }
      syncWatchSummary()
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
        guard let session = watched.values.first(where: { $0.id == result.id }),
          let grant = controlGrantRevisions[session.stream],
          ControlResultPolicy.accepts(
            revision: result.revision, grantRevision: grant, authorized: true)
        else { return }
        applyControlResult(result, stream: session.stream)
      } else {
        operationResult = try decoder.decode(OperationResult.self, from: body)
      }
    case (.viewer, .viewing, .controlStatus):
      let result = try decoder.decode(WindowControlResult.self, from: body)
      guard let session = watched.values.first(where: { $0.id == result.id }),
        ControlResultPolicy.accepts(
          revision: result.revision, grantRevision: controlGrantRevisions[session.stream],
          authorized: controlGrantRevisions[session.stream] != nil)
      else { return }
      applyControlResult(result, stream: session.stream)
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

  func end(_ reason: EndReason, notice message: String? = nil) {
    let label = message ?? reason.label
    guard let channel else {
      reset(label)
      return
    }
    host?.stop()
    host = nil
    retireViewer(notifySource: false)
    reconnectTask?.cancel()
    reconnectTask = nil
    cancelStableReset()
    reconnectContext = nil
    reconnectAwaitingAccess = false
    reconnectBackoff.reset()
    reconnectPeerPin = nil
    access = nil
    preview = nil
    requestedPreview = nil
    phase = .closing
    notice = label
    do {
      try channel.send(.end, reason)
      armDeadline(seconds: 2)
    } catch { reset(label) }
  }

  /// Stops a reconnect attempt. When a link is still attached, tell the
  /// source before closing so it does not keep waiting for this viewer.
  private func finishReconnect(_ message: String) {
    reconnectTask?.cancel()
    reconnectTask = nil
    cancelStableReset()
    reconnectContext = nil
    reconnectAwaitingAccess = false
    reconnectBackoff.reset()
    if channel != nil {
      end(.stopped, notice: message)
    } else {
      reset(message)
    }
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
    phase == .viewing && watched[stream] != nil
      && videoScope.allowsPresentation(connection: connection, stream: stream)
  }

  private func receiveVideo(_ frame: ReceivedFrame, from connection: UUID) {
    guard phase == .viewing, let session = watched[frame.stream],
          videoScope.isCurrent(connection: connection, stream: frame.stream)
    else { return }
    if canPresent(connection: connection, stream: frame.stream) {
      session.window.receive(frame)
    } else if frame.keyframe {
      // The datagram can arrive before its reliable start status. Keep at most
      // one keyframe; never decode or show until that exact status succeeds.
      pendingKeyframes[frame.stream] = frame
    }
  }

  /// Starts watching one granted window. Nothing is presented before approval.
  func watch(window id: String, selectedAt: UInt64 = VideoStatistics.now()) {
    guard phase == .viewing, features.contains(.scopedWindowVideo),
          receiverStarted, let channel, let access, nextStream < UInt64.max,
          let entry = access.viewableWindows.first(where: { $0.id == id })
    else { return }
    guard !isWatching(window: id) else { return }
    windowVideoProblems.removeValue(forKey: WindowTarget(peerPin: channel.peerPin, windowID: id))
    if !features.contains(.multiWindow) {
      retireViewer(notifySource: true)
    }
    guard phase == .viewing, self.channel === channel else { return }
    nextStream += 1
    let stream = nextStream
    guard videoScope.begin(window: id, stream: stream) else { return }
    let title = "\(entry.window.application) · \(entry.window.windowTitle)"
    let viewer = ViewerWindow(
      peer: peerName, windowTitle: entry.window.windowTitle, pin: peerPin ?? "",
      selectedAt: selectedAt)
    let session = WatchedViewer(
      title: title, window: viewer,
      request: scopedVideoRequest(id: id, revision: access.revision, stream: stream))
    do {
      try startViewer(session, on: channel)
      viewer.show()
    } catch {
      recordVideoFailure(error.localizedDescription, window: id)
      stopViewer(stream: stream, notifySource: false)
      failConnection(error.localizedDescription)
    }
  }

  private func startViewer(_ session: WatchedViewer, on channel: ControlChannel) throws {
    let stream = session.stream
    let connection = videoLink
    watched[stream] = session
    try channel.setVideoStreams(Array(watched.keys))
    try channel.send(.videoStart, session.request)
    configureViewer(session.window, id: session.id, connection: connection, stream: stream)
    syncWatchSummary()
    if session.window.isFocused { try sendControlEvent(.focus, stream: stream, focused: true) }
    videoDeadlines[stream] = Task { [weak self, firstFrameTimeout] in
      do { try await Task.sleep(for: firstFrameTimeout) } catch { return }
      guard !Task.isCancelled, let self, self.videoDeadlines[stream] != nil,
        self.videoLink == connection, let current = self.watched[stream] else { return }
      if current.restoring {
        self.beginViewerReconnect()
      } else {
        self.recordVideoFailure("等待窗口画面超时，可重新选择窗口", window: current.id)
        self.stopViewer(stream: stream, notifySource: true)
      }
    }
  }

  private func retryViewerStart(
    _ session: WatchedViewer, after revision: UInt64?, on channel: ControlChannel
  ) -> Bool {
    guard !session.retriedStart, let revision, revision > session.request.revision,
      let access, access.revision >= revision,
      access.viewableWindows.contains(where: { $0.id == session.id }),
      nextStream < UInt64.max, self.channel === channel
    else { return false }
    nextStream += 1
    guard videoScope.begin(window: session.id, stream: nextStream) else { return false }
    _ = detachViewer(stream: session.stream)
    let replacement = WatchedViewer(
      title: session.title, window: session.window,
      request: ScopedVideoRequest(
        id: session.id, revision: access.revision, stream: nextStream, fec: session.request.fec),
      retriedStart: true, restoring: session.restoring)
    do {
      try startViewer(replacement, on: channel)
    } catch {
      recordVideoFailure(error.localizedDescription, window: session.id)
      stopViewer(stream: replacement.stream, notifySource: true)
      failConnection(error.localizedDescription)
    }
    return true
  }

  private func recordVideoFailure(_ message: String, window id: String) {
    if let pin = peerPin {
      windowVideoProblems[WindowTarget(peerPin: pin, windowID: id)] = message
    }
    notice = message
  }

  private func configureViewer(
    _ viewer: ViewerWindow, id: String, connection: UUID, stream: UInt64
  ) {
    viewer.canPresent = { [weak self] in self?.canPresent(connection: connection, stream: stream) == true }
    viewer.onFirstPicture = { [weak self] in
      guard self?.canPresent(connection: connection, stream: stream) == true else { return }
      self?.videoDeadlines.removeValue(forKey: stream)?.cancel()
      self?.scheduleStableReset()
    }
    viewer.onStats = { [weak self] metrics in
      DispatchQueue.main.async {
        guard self?.canPresent(connection: connection, stream: stream) == true else { return }
        self?.viewerStatsByStream[stream] = metrics
        self?.syncWatchSummary()
      }
    }
    viewer.onPointerDown = { [weak self] in
      guard let self, self.controlAuthorized(for: stream) else { return }
      self.beginOperation(stream: stream)
    }
    viewer.onGesture = { [weak self] action, start, end, clickCount in
      self?.sendControl(
        action, stream: stream, start: start, end: end, clickCount: clickCount)
    }
    viewer.onRequestControl = { [weak self] in
      self?.request(.controlRequest, window: id)
    }
    viewer.onResize = { [weak self] size in
      guard self?.watched[stream]?.window.isFocused == true else { return }
      self?.sendControl(
        .resize, stream: stream, width: Double(size.width), height: Double(size.height))
    }
    viewer.onFocus = { [weak self] focused in self?.sendFocus(focused, stream: stream) }
    viewer.onRetryReconnect = { [weak self] in self?.retryReconnectNow() }
    viewer.onEndReconnect = { [weak self] in self?.endReconnect() }
    viewer.updateControl(viewerControlState(for: stream))
    if controlAuthorized(for: stream), controlGrantRevisions[stream] == nil {
      controlGrantRevisions[stream] = access?.revision
    }
    viewer.onClose = { [weak self] in
      guard self?.videoLink == connection, self?.watched[stream] != nil else { return }
      self?.stopViewer(stream: stream, notifySource: true)
    }
  }

  func stopWatching() {
    if reconnectContext != nil {
      retireViewer(notifySource: false)
      finishReconnect("已结束重连")
    } else {
      retireViewer(notifySource: true)
    }
  }

  func stopWatching(window id: String) {
    for stream in watched.filter({ $0.value.id == id }).map(\.key) {
      stopViewer(stream: stream, notifySource: true)
    }
    if let item = reconnectWindows.removeValue(forKey: id) {
      item.window.onClose = nil
      item.window.close()
      syncReconnectContextWindows()
      if reconnectWindows.isEmpty, reconnectContext != nil {
        finishReconnect("已结束重连")
      }
    }
  }

  func focusWindow(window id: String) {
    guard let session = watched.values.first(where: { $0.id == id }) else { return }
    session.window.activate()
  }

  private func detachViewer(stream: UInt64) -> WatchedViewer? {
    guard let session = watched.removeValue(forKey: stream) else { return nil }
    videoDeadlines.removeValue(forKey: stream)?.cancel()
    pendingKeyframes.removeValue(forKey: stream)
    viewerStatsByStream.removeValue(forKey: stream)
    sentFocus.removeValue(forKey: stream)
    controlGrantRevisions.removeValue(forKey: stream)
    pendingResizeSequences.removeValue(forKey: stream)
    _ = videoScope.acceptStop(connection: videoLink, stream: stream)
    session.window.onClose = nil
    session.window.onFocus = nil
    return session
  }

  private func stopViewer(stream: UInt64, notifySource: Bool) {
    guard let session = detachViewer(stream: stream) else { return }
    if notifySource, let channel {
      do {
        try channel.send(.videoStop, ScopedVideoStop(id: session.id, stream: stream))
      } catch {
        // A stop that never entered the reliable queue must still release
        // the source slot. Link teardown does that and reconnects remaining viewers.
        channel.close()
      }
    }
    try? channel?.setVideoStreams(Array(watched.keys))
    session.window.close()
    syncWatchSummary()
  }

  private func syncWatchSummary() {
    watchedCount = watched.count
    guard let latest = watched.values.max(by: { $0.stream < $1.stream }) else {
      watchingTitle = nil
      viewerStats = nil
      viewerProblem = nil
      controlStatus = nil
      return
    }
    watchingTitle = watched.count == 1 ? latest.title : "\(watched.count) 个窗口正在观看"
    viewerStats = viewerStatsByStream[latest.stream]
    controlStatus = latest.feedback.status
  }

  private func beginOperation(stream: UInt64) {
    watched[stream]?.feedback.begin(after: nextControlSequence)
    watched[stream]?.window.updateControl(viewerControlState(for: stream))
    syncWatchSummary()
  }

  private func applyControlResult(_ result: WindowControlResult, stream: UInt64) {
    guard let session = watched[stream] else { return }
    if pendingResizeSequences[stream] == result.sequence {
      pendingResizeSequences.removeValue(forKey: stream)
      if result.outcome == .applied, let width = result.width, let height = result.height {
        session.window.applyRemoteSize(width: width, height: height)
      } else {
        session.window.restorePictureLayout()
      }
    }
    guard watched[stream]?.feedback.receive(result) == true else { return }
    session.window.updateControl(viewerControlState(for: stream))
    if result.outcome == .denied {
      // A denied focus sync must be retried before the next gesture.
      sentFocus[stream] = nil
    } else if ControlResultPolicy.needsFocusResync(
      result, viewerFocused: session.window.isFocused,
      authorized: controlAuthorized(for: stream), lastFocusSent: sentFocus[stream])
    {
      // The source gate missed a focus change while our app was activating.
      // Re-sync before the next click instead of silently ignoring gestures.
      sentFocus[stream] = false
      sendFocus(true, stream: stream)
    }
    syncWatchSummary()
  }

  private func scopedVideoRequest(
    id: String, revision: UInt64, stream: UInt64
  ) -> ScopedVideoRequest {
    ScopedVideoRequest(
      id: id, revision: revision, stream: stream,
      fec: videoFEC && features.contains(.videoFEC) ? true : nil)
  }

  private func beginViewerReconnect() {
    guard side == .viewer, purpose == .resume || reconnectContext != nil, let target else {
      reset("连接已断开")
      return
    }
    refreshPeer?(target.id)
    let resolved = peerResolver?(target.id) ?? target
    detachActiveViewersForReconnect()
    reconnectContext = ReconnectContext(
      target: resolved, windows: reconnectWindows.mapValues(\.title))
    reconnectAwaitingAccess = false
    cancelDeadline()
    cancelStableReset()
    channel?.stopVideo()
    channel?.close()
    channel = nil
    receiverStarted = false
    videoScope.replaceConnection(nil)
    access = nil
    features = []
    controlStatus = nil
    operationResult = nil
    notice = "连接中断，正在重连…"
    phase = .reconnecting
    markReconnectWindowsReconnecting()
    ensureReconnectLoop()
  }

  private func detachActiveViewersForReconnect() {
    for (stream, session) in watched {
      videoDeadlines.removeValue(forKey: stream)?.cancel()
      pendingKeyframes.removeValue(forKey: stream)
      viewerStatsByStream.removeValue(forKey: stream)
      _ = videoScope.acceptStop(connection: videoLink, stream: stream)
      reconnectWindows[session.id] = ReconnectWindow(title: session.title, window: session.window)
      session.window.onClose = nil
    }
    watched.removeAll()
    videoDeadlines.removeAll()
    pendingKeyframes.removeAll()
    viewerStatsByStream.removeAll()
    sentFocus.removeAll()
    controlGrantRevisions.removeAll()
    pendingResizeSequences.removeAll()
    syncWatchSummary()
    syncReconnectContextWindows()
  }

  private func syncReconnectContextWindows() {
    guard let context = reconnectContext else { return }
    reconnectContext = ReconnectContext(
      id: context.id, target: context.target, windows: reconnectWindows.mapValues(\.title))
  }

  private func configureReconnectWindowClose(_ id: String) {
    guard let item = reconnectWindows[id] else { return }
    item.window.onRetryReconnect = { [weak self] in self?.retryReconnectNow() }
    item.window.onEndReconnect = { [weak self] in self?.endReconnect() }
    item.window.onClose = { [weak self] in self?.closeReconnectWindow(id) }
  }

  private func markReconnectWindowsReconnecting() {
    for id in reconnectWindows.keys {
      configureReconnectWindowClose(id)
      reconnectWindows[id]?.window.beginReconnecting()
    }
  }

  private func discardReconnectWindow(_ id: String) {
    guard let item = reconnectWindows.removeValue(forKey: id) else { return }
    item.window.onClose = nil
    item.window.close()
    syncReconnectContextWindows()
  }

  private func closeReconnectWindow(_ id: String) {
    discardReconnectWindow(id)
    guard reconnectContext != nil, reconnectWindows.isEmpty, watched.isEmpty else { return }
    finishReconnect("已结束重连")
  }

  private func beginSourceReconnect(_ pin: String) {
    cancelDeadline()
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
    let token = UUID()
    reconnectLoopToken = token
    reconnectTask = Task { [weak self] in
      await self?.runReconnectLoop(token)
    }
  }

  private func finishReconnectLoop(_ token: UUID) {
    if reconnectLoopToken == token { reconnectTask = nil }
  }

  private func runReconnectLoop(_ token: UUID) async {
    while !Task.isCancelled, token == reconnectLoopToken {
      guard let context = reconnectContext, let transport else {
        finishReconnectLoop(token)
        return
      }
      if phase == .viewing {
        // The helloAck arrived while the loop was backing off. The access
        // deadline owns this resumed session now; never dial over it.
        finishReconnectLoop(token)
        return
      }
      refreshPeer?(context.target.id)
      let target = peerResolver?(context.target.id) ?? context.target
      if target.name != context.target.name || target.addresses != context.target.addresses {
        reconnectContext = ReconnectContext(
          id: context.id, target: target, windows: context.windows)
      }
      do {
        let link = try await transport.connect(to: target)
        guard token == reconnectLoopToken, !Task.isCancelled, reconnectContext != nil,
          phase != .viewing
        else {
          link.close()
          finishReconnectLoop(token)
          return
        }
        guard link.peerPin == target.id else {
          link.close()
          throw SharingError.invalidMessage
        }
        attachReconnect(link)
        purpose = .resume
        try link.send(
          .hello,
          Hello(name: name, purpose: .resume, features: .supported))
        let deadline = ContinuousClock.now + .seconds(8)
        while !Task.isCancelled, token == reconnectLoopToken, reconnectContext != nil,
          phase == .hello, ContinuousClock.now < deadline {
          try? await Task.sleep(for: .milliseconds(100))
        }
        if phase == .viewing {
          finishReconnectLoop(token)
          return
        }
      } catch {
        guard token == reconnectLoopToken, reconnectContext != nil else {
          finishReconnectLoop(token)
          return
        }
      }
      if Task.isCancelled || token != reconnectLoopToken { break }
      let delay = reconnectBackoff.next()
      do {
        try await Task.sleep(for: .milliseconds(delay))
      } catch {
        break
      }
    }
    finishReconnectLoop(token)
  }

  private func attachReconnect(_ link: ControlChannel) {
    connectionCount += 1
    cancelDeadline()
    channel?.close()
    channel = link
    videoLink = UUID()
    videoScope.replaceConnection(videoLink)
    receiverStarted = false
    nextStream = 0
    nextControlSequence = 0
    sentFocus.removeAll()
    controlGrantRevisions.removeAll()
    pendingResizeSequences.removeAll()
    features = []
    access = nil
    controlStatus = nil
    reconnectAwaitingAccess = false
    phase = .hello
    armDeadline(seconds: 8)
    startReceiveLoop(link)
  }

  private func resumeReconnectViewer(_ viewer: ViewerWindow, entry: WindowEntry) -> Bool {
    guard let channel, let access, nextStream < UInt64.max else {
      failReconnectViewer("无法恢复原窗口")
      return false
    }
    let selectedAt = VideoStatistics.now()
    nextStream += 1
    let stream = nextStream
    guard videoScope.begin(window: entry.id, stream: stream) else {
      failReconnectViewer("无法恢复原窗口授权")
      return false
    }
    let title = "\(entry.application) · \(entry.windowTitle)"
    viewer.onClose = nil
    viewer.prepareForReconnect(selectedAt: selectedAt)
    let session = WatchedViewer(
      title: title, window: viewer,
      request: scopedVideoRequest(id: entry.id, revision: access.revision, stream: stream),
      restoring: true)
    do {
      try startViewer(session, on: channel)
      return true
    } catch {
      // A failed focus/start send means the resumed link is gone. Start a new
      // reconnect before returning so the caller never clears that state.
      beginViewerReconnect()
      return false
    }
  }

  private func failReconnectViewer(_ message: String) {
    reconnectTask?.cancel()
    reconnectTask = nil
    cancelStableReset()
    reconnectContext = nil
    reconnectAwaitingAccess = false
    reconnectBackoff.reset()
    cancelDeadline()
    notice = message
    retireViewer(notifySource: false)
    viewerProblem = message
    if channel == nil {
      reset(message)
    } else {
      phase = .viewing
    }
  }

  private func scheduleStableReset() {
    cancelStableReset()
    let generation = stableResetGeneration
    reconnectStableTask = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(5)) } catch { return }
      guard !Task.isCancelled, let self, self.stableResetGeneration == generation,
        self.phase == .viewing, self.reconnectContext == nil
      else { return }
      self.reconnectBackoff.reset()
    }
  }

  func retryReconnectNow() {
    guard side == .viewer else { return }
    if reconnectContext == nil {
      // Access may already be restored while a reconnected window still
      // waits for its first frame; start a fresh reconnect attempt from here.
      guard phase == .viewing, !videoDeadlines.isEmpty else { return }
      beginViewerReconnect()
      return
    }
    guard phase == .reconnecting || phase == .hello || phase == .viewing else { return }
    reconnectTask?.cancel()
    reconnectTask = nil
    reconnectBackoff.reset()
    reconnectAwaitingAccess = false
    cancelDeadline()
    channel?.close()
    channel = nil
    phase = .reconnecting
    notice = "正在立即重连…"
    if let pin = reconnectContext?.target.id { refreshPeer?(pin) }
    markReconnectWindowsReconnecting()
    ensureReconnectLoop()
  }

  func endReconnect() {
    let wasSource = side == .source
    if wasSource, let pin = reconnectPeerPin {
      try? store.restrict { $0[pin]?.allowedWindows.removeAll() }
    }
    if wasSource {
      reset("已停止共享")
    } else {
      finishReconnect("已结束重连")
    }
  }

  #if ORIEL_TESTING
  var syntheticVideoForTesting = false

  func dropLinkForTesting() {
    channel?.close()
  }
  #endif

  private func retireViewer(notifySource: Bool) {
    for stream in Array(watched.keys) {
      stopViewer(stream: stream, notifySource: notifySource)
    }
    for id in Array(reconnectWindows.keys) {
      let item = reconnectWindows.removeValue(forKey: id)
      item?.window.onClose = nil
      item?.window.close()
    }
    for task in videoDeadlines.values { task.cancel() }
    videoDeadlines.removeAll()
    pendingKeyframes.removeAll()
    viewerStatsByStream.removeAll()
    sentFocus.removeAll()
    controlGrantRevisions.removeAll()
    pendingResizeSequences.removeAll()
    syncWatchSummary()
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
    do { try channel?.send(kind, request) } catch { failConnection(error.localizedDescription) }
  }

  private func controlAuthorized(for stream: UInt64) -> Bool {
    guard phase == .viewing, features.contains(.windowControl),
      let session = watched[stream],
      access?.viewableWindows.first(where: { $0.id == session.id })?.control == true
    else { return false }
    return true
  }

  private func viewerControlState(for stream: UInt64) -> ViewerControlState {
    let authorized = controlAuthorized(for: stream)
    guard let session = watched[stream],
      let item = access?.viewableWindows.first(where: { $0.id == session.id })
    else {
      return ViewerControlState(
        authorized: authorized, requested: false, canRequest: false,
        status: watched[stream]?.feedback.status)
    }
    let requested = item.controlRequested && !authorized
    let canRequest = !authorized && !requested
      && features.contains(.windowControl) && features.contains(.controlRequests)
    return ViewerControlState(
      authorized: authorized, requested: requested, canRequest: canRequest,
      status: session.feedback.status)
  }

  private func sendFocus(_ focused: Bool, stream: UInt64) {
    do {
      try sendControlEvent(.focus, stream: stream, focused: focused)
    } catch {
      failConnection("无法发送窗口控制 · \(error.localizedDescription)")
    }
  }

  /// Sends a control event and lets the caller decide how a send failure is
  /// handled (for example restarting reconnect instead of clearing state).
  private func sendControlEvent(
    _ action: WindowControlAction, stream: UInt64, focused: Bool? = nil,
    start: CGPoint? = nil, end: CGPoint? = nil,
    width: Double? = nil, height: Double? = nil,
    clickCount: Int? = nil
  ) throws {
    guard let session = watched[stream], controlAuthorized(for: stream),
      let access, let channel else { return }
    let isFocused = focused ?? session.window.isFocused
    guard action == .focus || isFocused else { return }
    if action != .focus, isFocused, sentFocus[session.stream] != true {
      // Window activation can deliver windowDidBecomeKey before the app is
      // active. Re-send focus(true) ahead of the gesture so the source gate
      // accepts the first click instead of silently pausing it.
      try sendControlEvent(.focus, stream: session.stream, focused: true)
    }
    guard nextControlSequence < UInt64.max else { return }
    if action != .focus { beginOperation(stream: session.stream) }
    nextControlSequence += 1
    let sequence = nextControlSequence
    let event = WindowControlEvent(
      id: session.id, revision: access.revision, sequence: sequence, action: action,
      focused: isFocused, x: start.map { Double($0.x) }, y: start.map { Double($0.y) },
      endX: end.map { Double($0.x) }, endY: end.map { Double($0.y) },
      width: width, height: height, clickCount: clickCount,
      pictureSize: start != nil && action != .find ? session.window.pictureSize : nil,
      pictureMicros: start != nil && action != .find ? (session.window.pictureMicros ?? 0) : nil)
    if action == .focus {
      sentFocus[session.stream] = isFocused
    }
    if action == .resize {
      pendingResizeSequences[session.stream] = sequence
    }
    try channel.send(action == .resize ? .resize : .input, event)
  }

  private func sendControl(
    _ action: WindowControlAction, stream: UInt64, focused: Bool? = nil,
    start: CGPoint? = nil, end: CGPoint? = nil,
    width: Double? = nil, height: Double? = nil,
    clickCount: Int? = nil
  ) {
    do {
      try sendControlEvent(
        action, stream: stream, focused: focused, start: start, end: end,
        width: width, height: height, clickCount: clickCount)
    } catch {
      failConnection("无法发送窗口控制 · \(error.localizedDescription)")
    }
  }

  /// A viewer whose link dies while sending keeps its windows and reconnects
  /// instead of dropping the whole session to idle.
  private func failConnection(_ message: String) {
    if side == .viewer, phase == .viewing, purpose == .resume {
      beginViewerReconnect()
    } else {
      reset(message)
    }
  }
}
