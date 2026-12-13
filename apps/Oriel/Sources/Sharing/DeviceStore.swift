import Foundation
import Security

struct PeerTrust: Codable {
  var name: String
  var canConnectToSource = false
  var approvedViewer = false
  var allowedWindows = Set<String>()
}

struct SavedDevices: Codable {
  let identity: LocalIdentity
  var peers = [String: PeerTrust]()  // SHA-256 of the DER SubjectPublicKeyInfo
}

@MainActor
final class DeviceStore {
  private(set) var saved: SavedDevices
  private(set) var needsSave = false
  private let persist: (Data) throws -> Void

  init(data: Data?, persist: @escaping (Data) throws -> Void) throws {
    self.persist = persist
    if let data {
      saved = try JSONDecoder().decode(SavedDevices.self, from: data)
    } else {
      saved = try SavedDevices(identity: .generate())
      try persist(JSONEncoder().encode(saved))
    }
  }

  func update(_ edit: (inout [String: PeerTrust]) -> Void) throws {
    var next = saved
    edit(&next.peers)
    try persist(JSONEncoder().encode(next))
    saved = next
    needsSave = false
  }

  // A locked keychain must never extend access in the running process.
  // Keep removals in memory and expose a retry if persistence fails.
  func restrict(_ edit: (inout [String: PeerTrust]) -> Void) throws {
    edit(&saved.peers)
    needsSave = true
    try saveRestrictions()
  }

  func saveRestrictions() throws {
    guard needsSave else { return }
    do { try persist(JSONEncoder().encode(saved)) } catch {
      throw NSError(
        domain: "Oriel", code: 1,
        userInfo: [
          NSLocalizedDescriptionKey:
            "本机已停止授权。请在退出前重试保存撤权。\(error.localizedDescription)"
        ])
    }
    needsSave = false
  }

  // Lab and CI builds do not have a stable code signature yet, so a Keychain
  // item would prompt for the login password after every rebuild. The file
  // store is opt-in through `ORIEL_DEVICE_STORE`, never used by a normal run.
  static func file(at url: URL) throws -> DeviceStore {
    let data = try? Data(contentsOf: url)
    return try DeviceStore(data: data) { data in
      try data.write(to: url, options: [.atomic])
    }
  }

  static func keychain(service: String = "dev.oriel.app.pairing.v1") throws -> DeviceStore {
    let item =
      [
        kSecClass: kSecClassGenericPassword,
        kSecAttrService: service,
        kSecAttrAccount: "local-device",
      ] as [CFString: Any]
    var query = item
    query[kSecReturnData] = true
    var value: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &value)
    guard status == errSecItemNotFound || (status == errSecSuccess && value is Data) else {
      throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
    }
    return try DeviceStore(data: value as? Data) { data in
      var result = SecItemUpdate(item as CFDictionary, [kSecValueData: data] as CFDictionary)
      if result == errSecItemNotFound {
        var newItem = item
        newItem[kSecValueData] = data
        newItem[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        result = SecItemAdd(newItem as CFDictionary, nil)
      }
      guard result == errSecSuccess else {
        throw NSError(domain: NSOSStatusErrorDomain, code: Int(result))
      }
    }
  }
}
