import Combine
import Darwin
import Foundation

// An approved receiver is not necessarily a source this Mac can connect to.
struct NearbyDeviceLabels {
  let status: String
  let action: String

  init(peer: PeerTrust?) {
    let canConnect = peer?.canConnectToSource == true
    if peer?.approvedViewer == true {
      status = canConnect ? "已双向配对" : "已批准为接收机"
    } else {
      status = canConnect ? "已配对" : "待审批"
    }
    action = canConnect ? "连接" : "请求配对"
  }
}

final class Discovery: NSObject, ObservableObject, NetServiceDelegate, NetServiceBrowserDelegate {
  @Published private(set) var machines = [DiscoveredMac]()
  @Published private(set) var problem: String?

  static func availableSources(
    _ machines: [DiscoveredMac], peers: [String: PeerTrust]
  ) -> [DiscoveredMac] {
    machines.filter { peers[$0.id]?.canConnectToSource == true }
  }

  private let browser = NetServiceBrowser()
  private let type: String
  private var publisher: NetService?
  private var services: [String: NetService] = [:]
  private var resolvedAt: [String: Date] = [:]
  private var ownCertificate = Data()
  private var running = false
  private var lastRefresh = Date.distantPast
  private var refreshPending = Set<String>()
  private var refreshGeneration = 0
  private var refreshCleanup: DispatchWorkItem?
  private var removalRefresh: DispatchWorkItem?
  private var periodicRefresh: DispatchSourceTimer?

  init(type: String = "_oriel._udp.") {
    self.type = type
    super.init()
  }

  deinit {
    periodicRefresh?.cancel()
    refreshCleanup?.cancel()
    removalRefresh?.cancel()
  }

  func start(name: String, port: UInt16, certificate: Data) {
    running = true
    ownCertificate = certificate
    let service = NetService(domain: "local.", type: type, name: name, port: Int32(port))
    publisher = service
    service.delegate = self
    // A DNS-SD TXT string is limited to 255 bytes including its key.
    var txt: [String: Data] = [:]
    for start in stride(from: 0, to: certificate.count, by: 220) {
      txt["cert\(start / 220)"] = certificate.subdata(
        in: start..<min(start + 220, certificate.count))
    }
    service.setTXTRecord(NetService.data(fromTXTRecord: txt))
    service.publish()
    browser.delegate = self
    browser.searchForServices(ofType: type, inDomain: "local.")
    // An idle viewer otherwise keeps whatever Bonjour last reported, even
    // after a peer restarts with a new port or address.
    let timer = DispatchSource.makeTimerSource(queue: .main)
    timer.schedule(deadline: .now() + 10, repeating: 10)
    timer.setEventHandler { [weak self] in self?.refresh() }
    timer.resume()
    periodicRefresh?.cancel()
    periodicRefresh = timer
  }

  func stop() {
    running = false
    refreshCleanup?.cancel()
    refreshCleanup = nil
    removalRefresh?.cancel()
    removalRefresh = nil
    periodicRefresh?.cancel()
    periodicRefresh = nil
    refreshPending.removeAll()
    refreshGeneration += 1
    browser.stop()
    publisher?.stop()
    for service in services.values {
      service.stopMonitoring()
      service.stop()
    }
    services.removeAll()
    resolvedAt.removeAll()
    machines = []
  }

  /// Re-runs the Bonjour search so a peer whose port, address or interface
  /// changed can be resolved again. Previous results stay visible until the
  /// new search reports or the grace period expires, avoiding UI flicker.
  func refresh(force: Bool = false) {
    guard running else { return }
    let now = Date()
    if !force {
      guard now.timeIntervalSince(lastRefresh) >= 2 else { return }
    }
    lastRefresh = now
    removalRefresh?.cancel()
    removalRefresh = nil
    refreshPending.formUnion(services.keys)
    refreshGeneration += 1
    let generation = refreshGeneration
    browser.stop()
    browser.searchForServices(ofType: type, inDomain: "local.")
    scheduleCleanup(generation: generation, pass: 1)
  }

  private func scheduleCleanup(generation: Int, pass: Int) {
    refreshCleanup?.cancel()
    let cleanup = DispatchWorkItem { [weak self] in
      guard let self, generation == self.refreshGeneration else { return }
      if pass == 1 && !self.refreshPending.isEmpty {
        // Give slow mDNS responses a second search before forgetting
        // devices that were healthy a moment ago.
        self.browser.stop()
        self.browser.searchForServices(ofType: self.type, inDomain: "local.")
        self.scheduleCleanup(generation: generation, pass: 2)
        return
      }
      for name in self.refreshPending {
        self.services.removeValue(forKey: name)?.stopMonitoring()
        self.resolvedAt.removeValue(forKey: name)
      }
      self.refreshPending.removeAll()
      self.rebuild()
    }
    refreshCleanup = cleanup
    DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: cleanup)
  }

  func netServiceBrowser(
    _ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool
  ) {
    refreshPending.remove(service.name)
    if let previous = services[service.name], previous !== service {
      previous.delegate = nil
      previous.stopMonitoring()
      previous.stop()
    }
    services[service.name] = service
    service.delegate = self
    service.resolve(withTimeout: 8)
  }

  func netServiceBrowser(
    _ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool
  ) {
    refreshPending.remove(service.name)
    services.removeValue(forKey: service.name)?.stopMonitoring()
    resolvedAt.removeValue(forKey: service.name)
    rebuild()
    guard running else { return }
    // NetServiceBrowser hands didRemove a different object than the resolved
    // service, so a late removal for a replaced same-name instance cannot be
    // told apart by identity. Re-search shortly after: if the service is still
    // advertised it is discovered again, and if it is gone the search simply
    // finds nothing.
    removalRefresh?.cancel()
    let work = DispatchWorkItem { [weak self] in self?.refresh(force: true) }
    removalRefresh = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
  }

  func netServiceDidResolveAddress(_ sender: NetService) {
    guard services[sender.name] === sender else { return }
    resolvedAt[sender.name] = Date()
    sender.startMonitoring()
    rebuild()
  }

  func netService(_ sender: NetService, didUpdateTXTRecord data: Data) {
    guard services[sender.name] === sender else { return }
    resolvedAt[sender.name] = Date()
    rebuild()
  }

  func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
    guard services[sender.name] === sender else { return }
    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self, weak sender] in
      guard let sender, self?.services[sender.name] === sender else { return }
      sender.resolve(withTimeout: 8)
    }
  }

  func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
    problem = "无法发现局域网设备，请检查网络连接与本地网络权限（\(errorDict[NetService.errorCode] ?? 0)）"
  }

  func netService(_ sender: NetService, didNotPublish errorDict: [String: NSNumber]) {
    problem = "无法发布本机的 Bonjour 服务（\(errorDict[NetService.errorCode] ?? 0)）"
  }

  private func rebuild() {
    struct Candidate {
      let mac: DiscoveredMac
      let resolvedAt: Date
    }
    let candidates = services.values.compactMap { service -> Candidate? in
      guard let record = service.txtRecordData(), record.count <= 2048 else { return nil }
      let txt = NetService.dictionary(fromTXTRecord: record)
      var cert = Data()
      for i in 0..<8 {
        guard let chunk = txt["cert\(i)"] else { break }
        cert.append(chunk)
      }
      guard !cert.isEmpty, cert != ownCertificate else { return nil }
      var addresses = [String]()
      for address in (service.addresses ?? []).compactMap(Self.numericEndpoint)
      where !addresses.contains(address) {
        addresses.append(address)
      }
      guard !addresses.isEmpty,
        let mac = try? DiscoveredMac(name: service.name, certificate: cert, addresses: addresses)
      else { return nil }
      return Candidate(mac: mac, resolvedAt: resolvedAt[service.name] ?? .distantPast)
    }
    // The same identity can briefly appear as two instances (for example a
    // restarted source whose old Bonjour record has not expired). Prefer the
    // most recently resolved instance so a stale port/address list loses.
    var seen = Set<String>()
    machines =
      candidates.sorted { $0.resolvedAt > $1.resolvedAt }.compactMap { candidate in
        guard seen.insert(candidate.mac.id).inserted else { return nil }
        return candidate.mac
      }.sorted { $0.name < $1.name }
  }

  private static func numericEndpoint(_ data: Data) -> String? {
    var address = sockaddr_storage()
    guard data.count >= MemoryLayout<sockaddr_in>.size,
      data.count <= MemoryLayout.size(ofValue: address)
    else { return nil }
    _ = withUnsafeMutableBytes(of: &address) { data.copyBytes(to: $0) }
    return withUnsafePointer(to: &address) { storage in
      storage.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        var port = [CChar](repeating: 0, count: Int(NI_MAXSERV))
        guard
          getnameinfo(
            sa, socklen_t(data.count), &host, socklen_t(host.count), &port,
            socklen_t(port.count), NI_NUMERICHOST | NI_NUMERICSERV) == 0
        else { return nil }
        let ip = String(cString: host)
        if Int32(sa.pointee.sa_family) == AF_INET6 {
          let parts = ip.split(separator: "%", maxSplits: 1)
          // Darwin formats link-local zones as %en0 and mDNSResponder fills
          // sin6_scope_id with the local interface index. Rust SocketAddr
          // accepts that numeric index for a scoped address; only map the
          // remote interface name when the scope id is missing, since names
          // do not have to match across the two Macs.
          var address6 = sockaddr_in6()
          withUnsafeMutableBytes(of: &address6) { _ = data.copyBytes(to: $0) }
          let scope =
            address6.sin6_scope_id != 0
            ? address6.sin6_scope_id
            : (parts.count == 2 ? if_nametoindex(String(parts[1])) : 0)
          let zone = scope != 0 ? "%\(scope)" : ""
          return "[\(parts[0])\(zone)]:\(String(cString: port))"
        }
        return "\(ip):\(String(cString: port))"
      }
    }
  }
}
