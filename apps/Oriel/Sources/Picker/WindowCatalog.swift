import Foundation

struct WindowTarget: Hashable {
  let peerPin: String
  let windowID: String
}

struct PickerOrigin: Identifiable {
  let id: String  // Paired public-key fingerprint
  let name: String

  var letter: String {
    guard let first = name.first(where: \.isLetter) else { return "M" }
    if first.isASCII { return String(first).uppercased() }
    let latin = String(first).applyingTransform(.toLatin, reverse: false) ?? ""
    let folded = latin.folding(options: .diacriticInsensitive, locale: nil).uppercased()
    return folded.first(where: { $0.isASCII && $0.isLetter }).map(String.init) ?? "M"
  }
}

struct PickerWindow: Identifiable {
  let origin: PickerOrigin
  let entry: WindowEntry
  var id: WindowTarget { WindowTarget(peerPin: origin.id, windowID: entry.id) }

  func matches(_ query: String) -> Bool {
    query.isEmpty || entry.application.localizedCaseInsensitiveContains(query)
      || entry.windowTitle.localizedCaseInsensitiveContains(query)
  }
}

struct PickerSource: Identifiable {
  let origin: PickerOrigin
  let windows: [PickerWindow]
  var id: String { origin.id }

  init?(origin: PickerOrigin, paired: Bool, access: AccessSnapshot?) {
    guard paired, let access, access.permissions.recording else { return nil }
    self.origin = origin
    windows = access.viewableWindows.map { PickerWindow(origin: origin, entry: $0.window) }
  }
}

struct WindowCatalog {
  var sources: [PickerSource] = []

  func window(_ target: WindowTarget) -> PickerWindow? {
    sources.first { $0.id == target.peerPin }?.windows.first { $0.entry.id == target.windowID }
  }

  func label(for origin: PickerOrigin) -> String {
    let namesakes = sources.filter { $0.id != origin.id && $0.origin.name == origin.name }
    guard !namesakes.isEmpty else { return origin.name }
    var length = 4
    while length < origin.id.count
      && namesakes.contains(where: { $0.id.prefix(length) == origin.id.prefix(length) })
    {
      length += 1
    }
    return "\(origin.name) · \(origin.id.prefix(length).uppercased())"
  }
}

/// History is local to this app run. Resolve IDs against the latest grants even on a Recent click.
struct PickerHistory {
  private(set) var targets: [WindowTarget] = []

  @discardableResult
  mutating func select(_ target: WindowTarget, in catalog: WindowCatalog) -> PickerWindow? {
    guard let window = catalog.window(target) else { return nil }
    targets.removeAll { $0 == target }
    targets.insert(target, at: 0)
    targets = Array(targets.prefix(16))
    return window
  }

  func hasUnavailableWindow(in catalog: WindowCatalog) -> Bool {
    targets.contains { target in
      catalog.sources.contains { $0.id == target.peerPin } && catalog.window(target) == nil
    }
  }
}
