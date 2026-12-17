import Foundation

// Contract for the source token gate. Compile against production
// ScopedVideoState when introduced. Fake results are ordinary callbacks in
// memory; this does not construct protocol payloads or contact a peer.
@main
private enum SourceScopeChecks {
  static func main() {
    let connection = UUID()
    let first: UInt64 = 1
    let second: UInt64 = 2
    let reopened: UInt64 = 3
    var state = ScopedVideoState()
    var mockEncoderSubmissions: [String] = []
    state.replaceConnection(connection)
    state.replaceGrants(["A", "B"])

    precondition(state.begin(window: "A", stream: first))
    precondition(!state.allowsSend(connection: connection, stream: first))
    precondition(state.begin(window: "B", stream: second))
    // Earlier lookup has now finished; its continuation is stale before it can
    // start capture, open the send gate, or complete the newer request.
    precondition(!state.isCurrent(connection: connection, stream: first))
    precondition(!state.begin(window: "A", stream: first))  // never reuse within one link
    precondition(!state.markReady(connection: connection, stream: first))
    precondition(state.markReady(connection: connection, stream: second))

    for (stream, fixture) in [(first, "A synthetic marker"), (second, "B synthetic marker")] {
      if state.allowsSend(connection: connection, stream: stream) {
        mockEncoderSubmissions.append(fixture)
      }
    }
    precondition(mockEncoderSubmissions == ["B synthetic marker"])

    state.replaceGrants(["A"])
    precondition(!state.isCurrent(connection: connection, stream: second))
    precondition(!state.allowsSend(connection: connection, stream: second))
    precondition(!state.begin(window: "B", stream: 4))

    precondition(state.begin(window: "A", stream: reopened))
    precondition(state.acceptStop(connection: connection, stream: reopened))
    precondition(!state.markReady(connection: connection, stream: reopened))
    precondition(!state.allowsSend(connection: connection, stream: reopened))
    print("PASS  superseded and revoked synthetic captures cannot submit a picture")
  }
}
