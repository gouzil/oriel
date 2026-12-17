/// Main-actor owner serializes actual backend updates; this value model
/// decides which completion may publish and never cancels an in-flight apply
/// merely to compete with it.
struct VideoQualityQueue<Value: Equatable> {
  struct Ticket: Equatable {
    let revision: UInt64
    let value: Value
  }
  private var revision: UInt64 = 0
  private var desired: Ticket?
  private var inFlight: Ticket?
  private var finished: UInt64 = 0

  mutating func select(_ value: Value) {
    revision += 1
    desired = Ticket(revision: revision, value: value)
  }

  mutating func next() -> Ticket? {
    guard inFlight == nil, let desired, desired.revision > finished else { return nil }
    inFlight = desired
    return desired
  }

  mutating func complete(_ ticket: Ticket) -> Bool {
    guard inFlight == ticket else { return false }
    inFlight = nil
    finished = ticket.revision
    return desired == ticket
  }

  mutating func cancel() {
    desired = nil
    inFlight = nil
  }
}
