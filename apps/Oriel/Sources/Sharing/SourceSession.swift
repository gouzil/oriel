import Combine
import Foundation

/// Exists only after an inbound resume handshake matches an approved viewer.
@MainActor
final class SourceSession: ObservableObject {
  @Published private(set) var windows: [WindowEntry] = []
  @Published private(set) var access: AccessSnapshot?
  @Published private(set) var inventoryError: String?

  private let pin: String
  private let store: DeviceStore
  private let source: WindowSource
  private let channel: ControlChannel
  private let features: SessionFeatures
  private let failed: (Error) -> Void
  private var controlled = Set<String>()
  private var requested = Set<String>()
  private var polling: Task<Void, Never>?
  private var enumeration: Task<Void, Never>?
  private var capture: Task<Void, Never>?
  private var pendingPreview: WindowRequest?
  private var active = true
  private var recordingEpoch = 0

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
    try refreshAccess()
    polling = Task {
      while !Task.isCancelled && active {
        try? await Task.sleep(for: .milliseconds(250))
        guard active else { return }
        do { try refreshAccess() } catch {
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
            }
          } catch {
            guard active else { return }
            windows = []
            inventoryError = error.localizedDescription
          }
          do { try refreshAccess() } catch {
            failed(error)
            return
          }
        }
        try? await Task.sleep(for: .seconds(1))
      }
    }
  }

  func stop() {
    active = false
    polling?.cancel()
    enumeration?.cancel()
    capture?.cancel()
    pendingPreview = nil
    windows = []
    access = nil
    requested.removeAll()
    controlled.removeAll()
  }

  private func refreshAccess() throws {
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
    let shares = visible.map {
      SharedWindow(
        window: $0, control: controlled.contains($0.id), controlRequested: requested.contains($0.id)
      )
    }
    var next = AccessSnapshot(
      permissions: permissions, windows: shares, revision: access?.revision ?? 0)
    guard next != access else { return }
    next.revision += 1
    try channel.send(.access, next)
    access = next
  }

  func allowViewing(_ id: String, allow: Bool) {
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
        guard source.permissions.accessibility, requested.contains(id) else { return }
        controlled.insert(id)
      } else {
        controlled.remove(id)
      }
      requested.remove(id)
      try refreshAccess()
    } catch { failed(error) }
  }

  var hasViewingGrants: Bool { store.saved.peers[pin]?.allowedWindows.isEmpty == false }

  func stopAllViewing() {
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
      guard features.contains(.controlRequests), let permitted, !permitted.control else { return }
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
}
