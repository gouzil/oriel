import Foundation

// Contract for the next implementation slice. Compile this executable with the
// production ScopedVideoState used both at frame intake and at presentation.
// That state deliberately does not exist in the baseline. No fake decoder,
// actual image, external network, AppKit window, or timers are required.
@main
private enum ViewerScopeChecks {
  static func main() {
    let connection = UUID()
    let newConnection = UUID()
    let first: UInt64 = 1
    let second: UInt64 = 2
    let third: UInt64 = 1
    var state = ScopedVideoState()

    state.replaceConnection(connection)
    state.replaceGrants(["A", "B"])
    precondition(state.begin(window: "A", stream: first))
    precondition(!state.allowsPresentation(connection: connection, stream: first))
    precondition(state.acceptStarted(connection: connection, stream: first, ok: true))
    precondition(state.allowsPresentation(connection: connection, stream: first))
    precondition(!state.acceptStarted(connection: connection, stream: first, ok: false))
    precondition(state.allowsPresentation(connection: connection, stream: first))

    // A callback may already be enqueued in the native presenter. Re-evaluate
    // at display time; checking only once at datagram receipt is insufficient.
    let queuedA = (connection: connection, stream: first)
    precondition(state.begin(window: "B", stream: second))
    precondition(!state.allowsPresentation(connection: queuedA.connection, stream: queuedA.stream))
    precondition(!state.allowsPresentation(connection: connection, stream: second))
    precondition(!state.acceptStarted(connection: connection, stream: first, ok: false))
    precondition(!state.acceptStop(connection: connection, stream: first))
    precondition(state.acceptStarted(connection: connection, stream: second, ok: true))
    precondition(state.allowsPresentation(connection: connection, stream: second))

    state.replaceGrants(["A"])
    precondition(!state.allowsPresentation(connection: connection, stream: second))
    precondition(!state.begin(window: "B", stream: 4))

    // Replacing a transport invalidates the old grant snapshot and never
    // restarts watching implicitly, even when the same window is granted again.
    state.replaceConnection(newConnection)
    precondition(!state.begin(window: "A", stream: third))
    state.replaceGrants(["A"])
    precondition(!state.allowsPresentation(connection: newConnection, stream: third))
    precondition(state.begin(window: "A", stream: third))
    precondition(!state.acceptStarted(connection: connection, stream: first, ok: true))
    precondition(!state.acceptStarted(connection: connection, stream: third, ok: true))
    precondition(state.acceptStarted(connection: newConnection, stream: third, ok: true))
    precondition(state.allowsPresentation(connection: newConnection, stream: third))
    precondition(!state.allowsPresentation(connection: connection, stream: third))

    precondition(state.acceptStop(connection: newConnection, stream: third))
    precondition(!state.allowsPresentation(connection: newConnection, stream: third))
    print("PASS  only the currently granted stream on the current connection can present")
  }
}
