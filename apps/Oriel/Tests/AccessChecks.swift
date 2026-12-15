import Foundation
import Security

// A separate executable drives the production session and QUIC stack. Only
// the window/TCC provider and persistence location are replaced.
@MainActor
private final class FixtureWindows: WindowSource {
  var permissions = Permissions(recording: false, accessibility: false)
  var enumerations = 0
  var captures = 0
  var holdCapture = false

  func windows() async throws -> [WindowEntry] {
    enumerations += 1
    return [.init(id: "A", title: "Shared fixture"), .init(id: "B", title: "Private fixture")]
  }

  func preview(_ id: String) async throws -> Data {
    captures += 1
    let frame = "\(id)/\(captures)"
    while holdCapture { try await Task.sleep(for: .milliseconds(20)) }
    return Data(frame.utf8)
  }
}

@main
private enum AccessChecks {
  static func reply(_ value: [String: Any]) throws {
    var line = try JSONSerialization.data(withJSONObject: value)
    line.append(10)
    FileHandle.standardOutput.write(line)
  }

  private static func checkNearbyLabels() {
    func check(_ peer: PeerTrust?, _ status: String, _ action: String) {
      let labels = NearbyDeviceLabels(peer: peer)
      guard labels.status == status && labels.action == action else {
        print("FAIL  expected \(status) / \(action), got \(labels.status) / \(labels.action)")
        exit(1)
      }
    }
    check(nil, "待审批", "请求配对")
    var peer = PeerTrust(name: "Fixture")
    check(peer, "待审批", "请求配对")
    peer.approvedViewer = true
    check(peer, "已批准为接收机", "请求配对")
    peer.canConnectToSource = true
    check(peer, "已双向配对", "连接")
    peer.approvedViewer = false
    check(peer, "已配对", "连接")
    peer.canConnectToSource = false
    check(peer, "待审批", "请求配对")
    print("PASS  nearby status distinguishes pairing direction without changing the action")
  }

  @MainActor static func main() async throws {
    let args = CommandLine.arguments
    if args.dropFirst() == ["--check-nearby-labels"] {
      checkNearbyLabels()
      return
    }
    if args.dropFirst() == ["--check-keychain"] {
      try checkKeychain()
      return
    }
    let path = URL(fileURLWithPath: args[1])
    let data = FileManager.default.fileExists(atPath: path.path) ? try Data(contentsOf: path) : nil
    let store = try DeviceStore(data: data) { try $0.write(to: path, options: .atomic) }
    let source = FixtureWindows()
    let model = SharingModel(name: args[2], store: store, windows: source)
    let bonjour = args.contains("--bonjour")
    let discovery = Discovery(type: "_oriel-check._udp.")
    try await model.start(address: bonjour ? "[::]:0" : "[::1]:0")
    let port = model.transport!.port
    let cert = store.saved.identity.certificate
    if bonjour { discovery.start(name: model.name, port: port, certificate: cert) }
    try reply(["port": port, "cert": cert.base64EncodedString()])
    while let line = await Task.detached(operation: { readLine() }).value {
      do {
        let command = try JSONSerialization.jsonObject(with: Data(line.utf8)) as! [String: Any]
        let id = command["id"] as? String ?? "A"
        let enabled = command["enabled"] as? Bool ?? false
        switch command["op"] as? String {
        case "status":
          let access = model.host?.access ?? model.access
          var result: [String: Any] = [
            "phase": String(describing: model.phase), "code": model.code,
            "endpoints": model.endpoints, "notice": model.notice, "peers": model.peers.count,
            "preview": model.preview != nil,
            "frame": model.preview.flatMap { String(data: $0.image, encoding: .utf8) } ?? "",
            "reads": source.enumerations, "captures": source.captures,
            "localWindows": model.host?.windows.map(\.id) ?? [],
            "windows": access?.windows.map(\.window.title) ?? [],
            "pending": access?.windows.filter(\.controlRequested).map(\.id) ?? [],
            "control": access?.windows.filter(\.control).map(\.id) ?? [],
            "operation": model.operationResult?.rawValue ?? "",
            "nearby": discovery.machines.map(\.name), "discoveryError": discovery.problem ?? "",
          ]
          result["recording"] = access?.permissions.recording
          result["ax"] = access?.permissions.accessibility
          try reply(result)
          continue
        case "connect":
          let mac: DiscoveredMac
          if bonjour {
            guard
              let found = discovery.machines.first(where: { $0.name == command["name"] as? String })
            else { throw SharingError.unreachable }
            mac = found
          } else {
            mac = try DiscoveredMac(
              name: command["name"] as! String,
              certificate: Data(base64Encoded: command["cert"] as! String)!,
              addresses: [command["address"] as! String])
          }
          model.connect(mac)
        case "match": model.confirmCode()
        case "approve": model.approve()
        case "end": model.end(EndReason(rawValue: command["reason"] as! String)!)
        case "revoke": model.revoke(model.peerPin ?? model.peers.keys.first!)
        case "permissions":
          source.permissions = Permissions(
            recording: command["recording"] as! Bool,
            accessibility: command["ax"] as! Bool)
        case "allowView": model.host?.allowViewing(id, allow: enabled)
        case "allowControl": model.host?.allowControl(id, allow: enabled)
        case "hold": source.holdCapture = enabled
        case "preview": model.request(.previewRequest, window: id)
        case "requestControl": model.request(.controlRequest, window: id)
        case "input": model.request(.input, window: id)
        case "resize": model.request(.resize, window: id)
        case "stop":
          model.stop()
          discovery.stop()
          try reply(["ok": true])
          return
        default: throw SharingError.invalidMessage
        }
        try reply(["ok": true])
      } catch { try reply(["error": error.localizedDescription]) }
    }
    model.stop()
    discovery.stop()
  }

  @MainActor private static func checkKeychain() throws {
    let service = "dev.oriel.test.\(UUID().uuidString)"
    let first = try DeviceStore.keychain(service: service)
    let item =
      [
        kSecClass: kSecClassGenericPassword, kSecAttrService: service,
        kSecAttrAccount: "local-device",
      ] as [CFString: Any]
    defer { SecItemDelete(item as CFDictionary) }
    try first.update { $0["fixture-pin"] = PeerTrust(name: "Fixture", approvedViewer: true) }
    let reopened = try DeviceStore.keychain(service: service)
    precondition(reopened.saved.identity.privateKey == first.saved.identity.privateKey)
    precondition(reopened.saved.peers["fixture-pin"]?.approvedViewer == true)
    try reopened.restrict { $0.removeAll() }
    let revoked = try DeviceStore.keychain(service: service)
    precondition(revoked.saved.peers.isEmpty)
    print("PASS  macOS Keychain reloads identity, pin and revocation")
  }
}
