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
  private var watches: [UInt64: Watch] = [:]
  private let concurrent: Bool

  init(concurrent: Bool = false) {
    self.concurrent = concurrent
  }

  /// A different transport neither inherits grants nor resumes old pictures.
  mutating func replaceConnection(_ next: UUID?) {
    guard next != connection else { return }
    connection = next
    grants = []
    lastStream = 0
    watches.removeAll()
  }

  mutating func replaceGrants(_ allowed: Set<String>) {
    guard connection != nil else { return }
    grants = allowed
    watches = watches.filter { grants.contains($0.value.window) }
  }

  /// Control requests are ordered. A stream number is used at most once per
  /// connection; a new connection has an independent numbering space.
  func canBegin(window: String, stream: UInt64) -> Bool {
    connection != nil && grants.contains(window) && stream > lastStream
  }

  @discardableResult
  mutating func begin(window: String, stream: UInt64) -> Bool {
    guard canBegin(window: window, stream: stream) else { return false }
    lastStream = stream
    if !concurrent { watches.removeAll() }
    watches[stream] = Watch(window: window, stream: stream)
    return true
  }

  func isCurrent(connection: UUID, stream: UInt64) -> Bool {
    guard self.connection == connection, let watch = watches[stream] else { return false }
    return grants.contains(watch.window)
  }

  @discardableResult
  mutating func markReady(connection: UUID, stream: UInt64) -> Bool {
    guard isCurrent(connection: connection, stream: stream) else { return false }
    watches[stream]?.ready = true
    return true
  }

  @discardableResult
  mutating func acceptStarted(connection: UUID, stream: UInt64, ok: Bool) -> Bool {
    guard watches[stream]?.ready == false else { return false }
    if ok { return markReady(connection: connection, stream: stream) }
    return acceptStop(connection: connection, stream: stream)
  }

  @discardableResult
  mutating func acceptStop(connection: UUID, stream: UInt64) -> Bool {
    guard isCurrent(connection: connection, stream: stream) else { return false }
    watches.removeValue(forKey: stream)
    return true
  }

  func allowsSend(connection: UUID, stream: UInt64) -> Bool {
    isCurrent(connection: connection, stream: stream) && watches[stream]?.ready == true
  }

  func allowsPresentation(connection: UUID, stream: UInt64) -> Bool {
    allowsSend(connection: connection, stream: stream)
  }
}
