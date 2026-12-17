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

  private let browser = NetServiceBrowser()
  private let type: String
  private var publisher: NetService?
  private var services: [String: NetService] = [:]
  private var ownCertificate = Data()

  init(type: String = "_oriel._udp.") {
    self.type = type
    super.init()
  }

  func start(name: String, port: UInt16, certificate: Data) {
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
  }

  func stop() {
    browser.stop()
    publisher?.stop()
    for service in services.values {
      service.stopMonitoring()
      service.stop()
    }
    services.removeAll()
    machines = []
  }

  func netServiceBrowser(
    _ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool
  ) {
    services[service.name] = service
    service.delegate = self
    service.resolve(withTimeout: 8)
  }

  func netServiceBrowser(
    _ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool
  ) {
    services.removeValue(forKey: service.name)?.stopMonitoring()
    rebuild()
  }

  func netServiceDidResolveAddress(_ sender: NetService) {
    sender.startMonitoring()
    rebuild()
  }

  func netService(_ sender: NetService, didUpdateTXTRecord data: Data) { rebuild() }

  func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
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
    var seen = Set<String>()
    machines = services.values.compactMap { service -> DiscoveredMac? in
      guard let record = service.txtRecordData(), record.count <= 2048 else { return nil }
      let txt = NetService.dictionary(fromTXTRecord: record)
      var cert = Data()
      for i in 0..<8 {
        guard let chunk = txt["cert\(i)"] else { break }
        cert.append(chunk)
      }
      guard !cert.isEmpty, cert != ownCertificate else { return nil }
      let addresses = (service.addresses ?? []).compactMap(Self.numericEndpoint)
      guard !addresses.isEmpty,
        let mac = try? DiscoveredMac(name: service.name, certificate: cert, addresses: addresses),
        seen.insert(mac.id).inserted
      else { return nil }
      return mac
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
          // Darwin formats link-local zones as %en0. Rust SocketAddr
          // accepts the numeric interface index for a scoped address.
          let parts = ip.split(separator: "%", maxSplits: 1)
          let zone = parts.count == 2 ? "%\(if_nametoindex(String(parts[1])))" : ""
          return "[\(parts[0])\(zone)]:\(String(cString: port))"
        }
        return "\(ip):\(String(cString: port))"
      }
    }
  }
}
