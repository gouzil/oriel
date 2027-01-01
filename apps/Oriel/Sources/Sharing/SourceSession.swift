import AppKit
import Combine
import Foundation

/// Exists only after an inbound resume handshake matches an approved viewer.
@MainActor
final class SourceSession: ObservableObject {
  @Published private(set) var windows: [WindowEntry] = []
  @Published private(set) var access: AccessSnapshot?
  @Published private(set) var inventoryError: String?
  @Published private(set) var videoStats: VideoMetrics?
  @Published private(set) var videoQualityStatus: String?
  @Published private(set) var videoProblem: String?
  @Published private(set) var controlStatus: WindowControlResult?
  @Published private(set) var activeVideoCount = 0

  @MainActor
  private final class ActiveVideo {
    let request: ScopedVideoRequest
    let openedMicros = CaptureGeometry.hostMicros()
    var gate: VideoSendGate?
    var startTask: Task<Void, Never>?
    var streamer: WindowStreamer?
    var stats: VideoMetrics?
    var qualityStatus: String?
    var controlGate = WindowControlState()
    var lastReportedControl: WindowControlResult?
    var lastAvailability: WindowControlAvailability?
    var lastGeometry: SourceVideoGeometry?

    init(_ request: ScopedVideoRequest) {
      self.request = request
    }

    func resetControl() {
      controlGate.reset()
      lastReportedControl = nil
      lastAvailability = nil
    }
  }

  private let pin: String
  private let store: DeviceStore
  private let source: WindowSource
  private let channel: ControlChannel
  private let features: SessionFeatures
  private let failed: (Error) -> Void
  private var controlled = Set<String>()
  // Revision of the access snapshot that granted control for each window.
  // Later unrelated access revisions must not invalidate control events.
  private var controlGrantRevision: [String: UInt64] = [:]
  private var requested = Set<String>()
  private var polling: Task<Void, Never>?
  private var enumeration: Task<Void, Never>?
  private var capture: Task<Void, Never>?
  private var pendingPreview: WindowRequest?
  private var active = true
  private var recordingEpoch = 0
  private var inventoryReady = false
  private var enumerationFailures = 0
  private var inventoryWaitStarted = ContinuousClock.now
  private var lastInventoryHeartbeat = ContinuousClock.now
  private let videoLink = UUID()
  private var videoScope = ScopedVideoState(concurrent: true)
  private var videos: [UInt64: ActiveVideo] = [:]
  private let videoQuota = VideoStreamQuota.device
  private var videoQuality: VideoQuality = .auto
  private var activationObservers: [NSObjectProtocol] = []
  private var controlPolling: Task<Void, Never>?

  var isStreaming: Bool { !videos.isEmpty }

  init(
    channel: ControlChannel, features: SessionFeatures, store: DeviceStore,
    source: WindowSource, failed: @escaping (Error) -> Void
  ) {
    self.channel = channel
    self.pin = channel.peerPin
    self.store = store
    self.source = source
    self.features = features
    self.failed = failed
  }

  func start() throws {
    videoScope.replaceConnection(videoLink)
    inventoryWaitStarted = .now
    lastInventoryHeartbeat = .now
    try refreshAccess()
    polling = Task {
      while !Task.isCancelled && active {
        try? await Task.sleep(for: .milliseconds(250))
        guard active else { return }
        // A hung enumeration must not keep a reconnecting viewer waiting
        // forever once its heartbeats stop being meaningful.
        if !inventoryReady, ContinuousClock.now - inventoryWaitStarted >= .seconds(20) {
          inventoryError = "窗口列表读取超时"
          inventoryReady = true
        }
        // While the inventory is still being enumerated, send a periodic
        // access snapshot so a reconnecting viewer knows the source is alive
        // and does not restart the handshake on its 8 s access timeout.
        let heartbeat =
          !inventoryReady && ContinuousClock.now - lastInventoryHeartbeat >= .seconds(1)
        if heartbeat { lastInventoryHeartbeat = .now }
        do { try refreshAccess(force: heartbeat) } catch {
          failed(error)
          return
        }
      }
    }
    enumeration = Task {
      while active && !Task.isCancelled {
        if source.permissions.recording {
          let epoch = recordingEpoch
          do {
            let current = try await source.windows()
            guard active else { return }
            if epoch == recordingEpoch {
              if windows != current { windows = current }
              inventoryError = nil
              enumerationFailures = 0
              inventoryReady = true
            }
          } catch {
            guard active else { return }
            // A transient enumeration failure is not an empty inventory.
            // Keep the previous window list and keep inventoryReady false
            // briefly so a reconnecting viewer waits for a real snapshot.
            // Do not hold it false forever: older viewers wait indefinitely
            // and a reconnect would restart enumeration in a loop. After a
            // short grace period report the last known list instead.
            inventoryError = error.localizedDescription
            enumerationFailures += 1
            if enumerationFailures >= 5 {
              inventoryReady = true
            }
          }
          do { try refreshAccess() } catch {
            failed(error)
            return
          }
        }
        if !source.permissions.recording {
          inventoryReady = true
          do { try refreshAccess() } catch {
            failed(error)
            return
          }
        }
        try? await Task.sleep(for: .seconds(1))
      }
    }
    #if ORIEL_TESTING
    guard startsControlPolling else { return }
    #endif
    controlPolling = Task {
      while active && !Task.isCancelled {
        await pollControl()
        try? await Task.sleep(for: .milliseconds(250))
      }
    }
  }

  func stop() {
    active = false
    polling?.cancel()
    enumeration?.cancel()
    capture?.cancel()
    controlPolling?.cancel()
    pendingPreview = nil
    stopAllVideos(notifyPeer: false)
    activationObservers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
    activationObservers.removeAll()
    videoScope.replaceConnection(nil)
    windows = []
    access = nil
    requested.removeAll()
    controlled.removeAll()
    controlGrantRevision.removeAll()
    videoStats = nil
    videoQualityStatus = nil
    videoProblem = nil
    controlStatus = nil
    activeVideoCount = 0
  }

  private func refreshAccess(force: Bool = false) throws {
    guard active, let peer = store.saved.peers[pin], peer.approvedViewer else {
      throw SharingError.unavailable
    }
    let permissions = source.permissions
    if !permissions.recording {
      if access?.permissions.recording == true { recordingEpoch += 1 }
      if !windows.isEmpty { windows = [] }
    }
    let visible = windows.filter { peer.allowedWindows.contains($0.id) }
    let ids = Set(visible.map(\.id))
    requested.formIntersection(ids)
    controlled.formIntersection(ids)
    if !permissions.accessibility { controlled.removeAll() }
    for video in videos.values where controlGrantRevision[video.request.id] != nil
      && !controlled.contains(video.request.id) {
      video.resetControl()
    }
    controlGrantRevision = controlGrantRevision.filter { controlled.contains($0.key) }
    let shares = visible.map {
      SharedWindow(
        window: $0, control: controlled.contains($0.id), controlRequested: requested.contains($0.id)
      )
    }
    videoScope.replaceGrants(ids)
    let revoked = videos.filter { !ids.contains($0.value.request.id) }.map(\.key)
    for stream in revoked {
      stopVideo(
        stream: stream, notifyPeer: true,
        reason: source.permissions.recording ? "源窗口已关闭或退出 · 请重新选择" : nil)
    }
    syncVideoSummary()
    var next = AccessSnapshot(
      permissions: permissions, windows: shares, revision: access?.revision ?? 0,
      inventoryReady: inventoryReady, inventoryError: inventoryError)
    let changed = next != access
    if !changed && !(force && !inventoryReady) { return }
    next.revision += 1
    try channel.send(.access, next)
    access = next
  }

  func allowViewing(_ id: String, allow: Bool) {
    if !allow { stopVideos(forWindow: id, notifyPeer: true) }
    do {
      try refreshAccess()
      if allow && !windows.contains(where: { $0.id == id }) { return }
      if allow {
        try store.update { $0[pin]?.allowedWindows.insert(id) }
      } else {
        try store.restrict { $0[pin]?.allowedWindows.remove(id) }
      }
      try refreshAccess()
    } catch { failed(error) }
  }

  func allowControl(_ id: String, allow: Bool) {
    do {
      try refreshAccess()
      if allow {
        guard source.permissions.accessibility, features.contains(.windowControl),
          requested.contains(id) else { return }
        controlled.insert(id)
        for video in videos.values where video.request.id == id {
          video.resetControl()
        }
        syncVideoSummary()
      } else {
        controlled.remove(id)
        controlGrantRevision.removeValue(forKey: id)
        for video in videos.values where video.request.id == id {
          video.resetControl()
        }
        syncVideoSummary()
      }
      requested.remove(id)
      try refreshAccess()
      if allow {
        // The snapshot just sent carried the new grant revision.
        controlGrantRevision[id] = access?.revision ?? 0
        prepareWindowControl(id)
      }
    } catch { failed(error) }
  }

  var hasViewingGrants: Bool { store.saved.peers[pin]?.allowedWindows.isEmpty == false }

  func stopAllViewing() {
    stopAllVideos(notifyPeer: true)
    do {
      try store.restrict { $0[pin]?.allowedWindows.removeAll() }
      objectWillChange.send()
      try refreshAccess()
    } catch { failed(error) }
  }

  private func sharedWindow(for request: WindowRequest) -> SharedWindow? {
    guard access?.revision == request.revision else { return nil }
    return access?.windows.first { $0.id == request.id }
  }

  private func servePreviews() async {
    defer { capture = nil }
    while active, let request = pendingPreview {
      pendingPreview = nil
      do {
        try refreshAccess()
        guard sharedWindow(for: request) != nil else { continue }
        let image = try? await source.preview(request.id)
        guard active else { return }
        // Consent may change or a newer request may arrive during capture.
        try refreshAccess()
        guard pendingPreview == nil, sharedWindow(for: request) != nil else { continue }
        try channel.send(.preview, WindowPreview(request: request, image: image ?? Data()))
      } catch {
        failed(error)
        return
      }
    }
  }

  func receive(_ kind: MessageKind, request: WindowRequest) throws {
    try refreshAccess()
    let permitted = sharedWindow(for: request)
    switch kind {
    case .previewRequest:
      guard features.contains(.jpegPreview), permitted != nil else { return }
      pendingPreview = request
      if capture == nil { capture = Task { await servePreviews() } }
    case .controlRequest:
      guard features.contains(.windowControl) else { return }
      // A request is only a pending flag with no side effect on the source
      // window. Accept it under the current access snapshot even if an
      // unrelated revision bump raced the receiver's request.
      guard let current = access?.windows.first(where: { $0.id == request.id }),
        !current.control else { return }
      requested.insert(request.id)
      try refreshAccess()
    case .input, .resize:
      // ORIE-5 supplies the actual operation only after focus validation.
      // Both operations must pass the same per-window gate at dispatch.
      let result: OperationResult = permitted?.control == true ? .unavailable : .denied
      try channel.send(.operationResult, result)
    default:
      throw SharingError.invalidMessage
    }
  }

  func receiveControl(_ kind: MessageKind, body: Data) async throws {
    guard kind == .input || kind == .resize else { throw SharingError.invalidMessage }
    try refreshAccess()
    let decoder = JSONDecoder()
    guard let event = try? decoder.decode(WindowControlEvent.self, from: body) else {
      try receive(kind, request: decoder.decode(WindowRequest.self, from: body))
      return
    }
    guard let video = videos.values.first(where: { $0.request.id == event.id }) else {
      try sendControlResult(WindowControlResult(
        id: event.id, revision: event.revision, sequence: event.sequence,
        outcome: .denied, message: "窗口未在共享"))
      return
    }
    guard let shared = access?.windows.first(where: { $0.id == event.id }), shared.control,
      ControlEventPolicy.accepts(
        revision: event.revision, grantRevision: controlGrantRevision[event.id])
    else {
      try sendControlResult(WindowControlResult(
        id: event.id, revision: event.revision, sequence: event.sequence,
        outcome: .denied, message: "窗口控制未授权或授权版本已变化"))
      return
    }
    if let rejection = video.controlGate.accept(event) {
      try sendControlResult(rejection)
      return
    }
    guard source.permissions.accessibility else {
      try sendControlResult(WindowControlResult(
        id: event.id, revision: event.revision, sequence: event.sequence,
        outcome: .unavailable, message: "源机缺少辅助功能权限"))
      return
    }
    if event.action == .focus {
      let availability = await source.controlAvailability(event.id)
      guard active,
        let current = access?.windows.first(where: { $0.id == event.id }), current.control,
        ControlEventPolicy.accepts(
          revision: event.revision, grantRevision: controlGrantRevision[event.id]),
        videos[video.request.stream] === video
      else { return }
      // A matching failure poll must still establish a recoverable availability status.
      video.lastAvailability = availability == .available ? availability : nil
      let result: WindowControlResult
      switch availability {
      case .available:
        result = WindowControlResult(
          id: event.id, revision: event.revision, sequence: event.sequence,
          outcome: event.focused ? .applied : .paused,
          message: event.focused ? "可操作" : "只读 · 接收窗口未聚焦")
      case .paused(let message):
        result = WindowControlResult(
          id: event.id, revision: event.revision, sequence: event.sequence,
          outcome: .paused, message: message)
      case .unavailable(let message):
        result = WindowControlResult(
          id: event.id, revision: event.revision, sequence: event.sequence,
          outcome: .unavailable, message: message)
      }
      try sendControlResult(result)
      return
    }
    let expected: MessageKind = event.action == .resize ? .resize : .input
    guard kind == expected else {
      try sendControlResult(WindowControlResult(
        id: event.id, revision: event.revision, sequence: event.sequence,
        outcome: .denied, message: "控制动作与消息类型不一致"))
      return
    }
    if !event.matchesPicture(since: video.streamer?.geometryStartMicros ?? video.openedMicros) {
      try sendControlResult(WindowControlResult(
        id: event.id, revision: event.revision, sequence: event.sequence,
        outcome: .paused, message: "窗口尺寸已变化，请等待新画面"))
      return
    }
    let result = await source.performControl(event)
    try sendControlResult(result)
    if event.action == .resize, result.outcome == .applied,
      let width = result.width, let height = result.height {
      video.streamer?.windowDidResize(width: width, height: height)
    }
  }

  // MARK: - Picture

  func setVideoQuality(_ quality: VideoQuality) {
    videoQuality = quality
    applyStreamQuality()
  }

  /// Stops sharing the picture with the connected viewer, keeping the session.
  func stopSharing() { stopAllVideos(notifyPeer: true) }

  #if ORIEL_TESTING
  /// Accepts a scoped video request without ScreenCaptureKit or real frames.
  var acceptsSyntheticVideo = false
  var startsControlPolling = true

  func pollControlForTesting() async { await pollControl() }

  func activateControlForTesting(_ request: ScopedVideoRequest) {
    let video = ActiveVideo(request)
    videos[request.stream] = video
    _ = videoScope.begin(window: request.id, stream: request.stream)
    _ = videoScope.markReady(connection: videoLink, stream: request.stream)
    video.controlGate.reset()
    syncVideoSummary()
  }
  #endif

  func requestVideo(_ request: ScopedVideoRequest) throws {
    guard active, features.contains(.scopedWindowVideo) else { return }
    try refreshAccess()
    guard let access, source.permissions.recording,
      access.viewableWindows.contains(where: { $0.id == request.id }) else {
      try channel.send(.videoStarted, ScopedVideoStatus(
        id: request.id, stream: request.stream, ok: false,
        message: "此窗口已关闭或未授权查看"))
      return
    }
    guard videoScope.canBegin(window: request.id, stream: request.stream) else {
      try channel.send(.videoStarted, ScopedVideoStatus(
        id: request.id, stream: request.stream, ok: false,
        message: "视频流编号已使用或无效"))
      return
    }
    let replacing = videos.filter {
      !features.contains(.multiWindow) || $0.value.request.id == request.id
    }.keys
    guard videoQuota.canAdd(active: videos.count - replacing.count) else {
      try channel.send(.videoStarted, ScopedVideoStatus(
        id: request.id, stream: request.stream, ok: false,
        message: "此 Mac 最多同时共享 \(videoQuota.maxStreams) 个窗口"))
      return
    }
    guard request.revision == access.revision else {
      // The updated snapshot was queued on this same ordered control link.
      let canRetry = request.revision > 0 && request.revision < access.revision
      try channel.send(.videoStarted, ScopedVideoStatus(
        id: request.id, stream: request.stream, ok: false,
        message: canRetry ? "窗口授权列表已更新，请重新选择窗口" : "窗口授权版本无效",
        retryRevision: canRetry ? access.revision : nil))
      return
    }
    guard videoScope.begin(window: request.id, stream: request.stream) else { return }
    for stream in replacing { stopVideo(stream: stream, notifyPeer: false) }
    #if ORIEL_TESTING
    if acceptsSyntheticVideo {
      videoProblem = nil
      let video = ActiveVideo(request)
      videos[request.stream] = video
      syncVideoSummary()
      applyStreamQuality()
      try channel.send(.videoStarted, ScopedVideoStatus(
        id: request.id, stream: request.stream, ok: true, message: ""))
      _ = videoScope.markReady(connection: videoLink, stream: request.stream)
      return
    }
    #endif
    videoProblem = nil
    let video = ActiveVideo(request)
    videos[request.stream] = video
    syncVideoSummary()
    applyStreamQuality()
    video.startTask = Task { [weak self] in await self?.startVideo(request) }
  }

  func requestVideoStop(_ request: ScopedVideoStop) {
    guard features.contains(.scopedWindowVideo),
          videos[request.stream]?.request.id == request.id
    else { return }
    stopVideo(stream: request.stream, notifyPeer: false)
  }

  private func isCurrent(_ request: ScopedVideoRequest) -> Bool {
    active && videos[request.stream]?.request == request
      && videoScope.isCurrent(connection: videoLink, stream: request.stream)
  }

  private func startVideo(_ request: ScopedVideoRequest) async {
    do {
      let window = try await source.capture(request.id)
      guard !Task.isCancelled, isCurrent(request) else { return }
      try refreshAccess()
      guard !Task.isCancelled, isCurrent(request), let video = videos[request.stream] else { return }
      let gate = VideoSendGate()
      video.gate = gate
      let channel = self.channel
      let quality = videoQuota.effectiveQuality(
        requested: videoQuality, active: videos.count)
      let supportsFEC = features.contains(.videoFEC)
      let streamer = WindowStreamer(
        window: window, quality: quality,
        send: { data, keyframe, micros in
          gate.send(keyframe: keyframe) {
            _ = try? channel.sendFrame(
              data, keyframe: keyframe, stream: request.stream,
              fec: request.fec == true && supportsFEC, sentMicros: micros)
          }
        },
        failed: { [weak self] message in
          DispatchQueue.main.async { self?.videoFailed(request, message) }
        },
        onStats: { [weak self] metrics in
          DispatchQueue.main.async {
            guard self?.isCurrent(request) == true else { return }
            self?.videos[request.stream]?.stats = metrics
            self?.syncVideoSummary()
          }
        },
        onQualityStatus: { [weak self] status in
          DispatchQueue.main.async {
            guard self?.isCurrent(request) == true else { return }
            self?.videos[request.stream]?.qualityStatus = status
            self?.syncVideoSummary()
          }
        },
        onGeometry: { [weak self] geometry in
          DispatchQueue.main.async { self?.geometryChanged(request, geometry) }
        })
      video.streamer = streamer
      try await streamer.start()
      guard !Task.isCancelled, isCurrent(request) else { return }
      try refreshAccess()
      guard !Task.isCancelled, isCurrent(request), videos[request.stream] === video else { return }
      let geometry = streamer.currentGeometry()
      if geometry.isValid { video.lastGeometry = geometry }
      try channel.send(.videoStarted, ScopedVideoStatus(
        id: request.id, stream: request.stream, ok: true, message: "",
        geometry: geometry.isValid ? geometry : nil))
      guard videoScope.markReady(connection: videoLink, stream: request.stream) else { return }
      gate.open()
      observeActivation()
      if controlled.contains(request.id) {
        prepareWindowControl(request.id)
      }
    } catch {
      guard !Task.isCancelled, isCurrent(request) else { return }
      stopVideo(stream: request.stream, notifyPeer: false)
      videoProblem = error.localizedDescription
      try? channel.send(.videoStarted, ScopedVideoStatus(
        id: request.id, stream: request.stream, ok: false, message: error.localizedDescription))
    }
  }

  private func videoFailed(_ request: ScopedVideoRequest, _ message: String) {
    guard isCurrent(request) else { return }
    stopVideo(stream: request.stream, notifyPeer: true, reason: message)
    videoProblem = message
  }

  private func geometryChanged(_ request: ScopedVideoRequest, _ geometry: SourceVideoGeometry) {
    guard isCurrent(request), geometry.isValid, let video = videos[request.stream] else { return }
    // Before videoStarted the initial geometry travels in the status message.
    guard let previous = video.lastGeometry else { return }
    guard previous != geometry else { return }
    video.lastGeometry = geometry
    try? channel.send(
      .videoGeometry,
      ScopedVideoGeometry(id: request.id, stream: request.stream, geometry: geometry))
  }

  private func stopVideos(forWindow id: String, notifyPeer: Bool) {
    for stream in videos.filter({ $0.value.request.id == id }).map(\.key) {
      stopVideo(stream: stream, notifyPeer: notifyPeer)
    }
  }

  private func stopAllVideos(notifyPeer: Bool, reason: String? = nil) {
    for stream in Array(videos.keys) {
      stopVideo(stream: stream, notifyPeer: notifyPeer, reason: reason)
    }
  }

  private func stopVideo(stream: UInt64, notifyPeer: Bool, reason: String? = nil) {
    guard let video = videos.removeValue(forKey: stream) else { return }
    let request = video.request
    video.gate?.close()
    video.gate = nil
    video.startTask?.cancel()
    video.startTask = nil
    video.streamer?.stop()
    video.streamer = nil
    _ = videoScope.acceptStop(connection: videoLink, stream: stream)
    if notifyPeer {
      try? channel.send(
        .videoStop, ScopedVideoStop(id: request.id, stream: stream, reason: reason))
    }
    if videos.isEmpty {
      videoStats = nil
      videoQualityStatus = nil
      videoProblem = nil
      controlStatus = nil
    }
    syncVideoSummary()
    applyStreamQuality()
  }

  private func syncVideoSummary() {
    activeVideoCount = videos.count
    guard let latest = videos.values.max(by: { $0.request.stream < $1.request.stream }) else {
      videoStats = nil
      videoQualityStatus = nil
      controlStatus = nil
      return
    }
    videoStats = latest.stats
    videoQualityStatus = latest.qualityStatus
    controlStatus = latest.lastReportedControl
  }

  private func applyStreamQuality() {
    let active = videos.count
    for video in videos.values {
      video.streamer?.updateQuality(
        videoQuota.effectiveQuality(requested: videoQuality, active: active))
    }
  }

  private func prepareWindowControl(_ id: String) {
    guard let revision = controlGrantRevision[id] else { return }
    Task { [weak self] in
      guard let self, self.active, self.controlGrantRevision[id] == revision else { return }
      do {
        try await self.source.prepareControl(id)
      } catch {
        guard self.active, self.controlGrantRevision[id] == revision else { return }
        self.reportControlFailure(id, error)
      }
    }
  }

  private func reportControlFailure(_ id: String, _ error: Error) {
    let result = WindowControlResult(
      id: id, revision: access?.revision ?? 0, sequence: 0,
      outcome: .unavailable, message: error.localizedDescription)
    let targets = videos.values.filter { $0.request.id == id }
    let alreadyReported = !targets.isEmpty && targets.allSatisfy { $0.lastReportedControl == result }
    for video in targets {
      video.lastReportedControl = result
      video.lastAvailability = nil
    }
    syncVideoSummary()
    guard !alreadyReported else { return }
    try? channel.send(.controlStatus, result)
  }

  private func sendControlResult(_ result: WindowControlResult) throws {
    if let video = videos.values.first(where: { $0.request.id == result.id }) {
      video.lastReportedControl = result
      syncVideoSummary()
    } else {
      controlStatus = result
    }
    try channel.send(.operationResult, result)
  }

  private func pollControl() async {
    guard active, features.contains(.windowControl), let access else { return }
    for video in Array(videos.values) {
      let request = video.request
      guard let shared = access.windows.first(where: { $0.id == request.id }) else { continue }
      let previous = video.lastReportedControl
      let availability: WindowControlAvailability
      if shared.control {
        availability = await source.controlAvailability(request.id)
      } else {
        availability = await source.windowAvailability(request.id)
      }
      guard active, videos[request.stream] === video, access.revision == self.access?.revision,
        video.lastReportedControl == previous, video.lastAvailability != availability
      else {
        continue
      }
      // Polling tracks window availability independently of individual operations.
      video.lastAvailability = availability
      let result: WindowControlResult
      switch availability {
      case .available:
        if shared.control {
          result = WindowControlResult(
            id: request.id, revision: access.revision, sequence: 0,
            outcome: video.controlGate.focused ? .applied : .paused,
            message: video.controlGate.focused ? "可操作" : "只读 · 接收窗口未聚焦")
        } else {
          result = WindowControlResult(
            id: request.id, revision: access.revision, sequence: 0,
            outcome: .applied, message: "只读")
        }
      case .paused(let message):
        result = WindowControlResult(
          id: request.id, revision: access.revision, sequence: 0,
          outcome: .paused, message: message)
      case .unavailable(let message):
        result = WindowControlResult(
          id: request.id, revision: access.revision, sequence: 0,
          outcome: .unavailable, message: message)
      }
      video.lastReportedControl = result
      syncVideoSummary()
      try? channel.send(.controlStatus, result)
    }
  }

  private func observeActivation() {
    guard activationObservers.isEmpty else { return }
    let center = NSWorkspace.shared.notificationCenter
    let observer = center.addObserver(
      forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        for video in self.videos.values {
          video.streamer?.frontmostApplicationChanged()
        }
      }
    }
    activationObservers.append(observer)
  }
}
