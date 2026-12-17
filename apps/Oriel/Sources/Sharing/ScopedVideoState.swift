import Foundation

/// Pure state for one direction of one approved picture session. The owner
/// supplies grants from the authenticated control link, not from frame data.
struct ScopedVideoState {
  private struct Watch {
    let window: String
    let stream: UInt64
    var ready = false
  }

  private var connection: UUID?
  private var grants: Set<String> = []
  private var lastStream: UInt64 = 0
  private var watch: Watch?

  /// A different transport neither inherits grants nor resumes old pictures.
  mutating func replaceConnection(_ next: UUID?) {
    guard next != connection else { return }
    connection = next
    grants = []
    lastStream = 0
    watch = nil
  }

  mutating func replaceGrants(_ allowed: Set<String>) {
    guard connection != nil else { return }
    grants = allowed
    if let watch, !grants.contains(watch.window) { self.watch = nil }
  }

  /// Control requests are ordered. A stream number is used at most once per
  /// connection; a new connection has an independent numbering space.
  @discardableResult
  mutating func begin(window: String, stream: UInt64) -> Bool {
    guard connection != nil, grants.contains(window), stream > lastStream else { return false }
    lastStream = stream
    watch = Watch(window: window, stream: stream)
    return true
  }

  func isCurrent(connection: UUID, stream: UInt64) -> Bool {
    guard self.connection == connection, let watch else { return false }
    return watch.stream == stream && grants.contains(watch.window)
  }

  @discardableResult
  mutating func markReady(connection: UUID, stream: UInt64) -> Bool {
    guard isCurrent(connection: connection, stream: stream) else { return false }
    watch?.ready = true
    return true
  }

  @discardableResult
  mutating func acceptStarted(connection: UUID, stream: UInt64, ok: Bool) -> Bool {
    if ok { return markReady(connection: connection, stream: stream) }
    return acceptStop(connection: connection, stream: stream)
  }

  @discardableResult
  mutating func acceptStop(connection: UUID, stream: UInt64) -> Bool {
    guard isCurrent(connection: connection, stream: stream) else { return false }
    watch = nil
    return true
  }

  func allowsSend(connection: UUID, stream: UInt64) -> Bool {
    isCurrent(connection: connection, stream: stream) && watch?.ready == true
  }

  func allowsPresentation(connection: UUID, stream: UInt64) -> Bool {
    allowsSend(connection: connection, stream: stream)
  }
}
