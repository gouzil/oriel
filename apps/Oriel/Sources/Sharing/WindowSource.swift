import AppKit
import ApplicationServices
import ScreenCaptureKit

@MainActor
protocol WindowSource {
  var permissions: Permissions { get }
  func windows() async throws -> [WindowEntry]
  func preview(_ id: String) async throws -> Data
  /// Resolves the live ScreenCaptureKit window for streaming. Sources that
  /// cannot capture (test fixtures) throw `.unavailable`.
  func capture(_ id: String) async throws -> SCWindow
}

extension WindowSource {
  func capture(_ id: String) async throws -> SCWindow { throw SharingError.unavailable }
}

@MainActor
struct MacWindows: WindowSource {
  var permissions: Permissions {
    .init(recording: CGPreflightScreenCaptureAccess(), accessibility: AXIsProcessTrusted())
  }

  private let bootSession: String? = {
    var bytes = [CChar](repeating: 0, count: 128)
    var length = bytes.count
    guard sysctlbyname("kern.bootsessionuuid", &bytes, &length, nil, 0) == 0 else { return nil }
    return String(cString: bytes)
  }()

  private func inventory() async throws -> [(WindowEntry, SCWindow)] {
    guard let bootSession, permissions.recording else { throw SharingError.unavailable }
    let content = try await SCShareableContent.excludingDesktopWindows(
      true, onScreenWindowsOnly: true)
    return content.windows.compactMap { window in
      guard window.windowLayer == 0, window.isOnScreen, !window.frame.isEmpty,
        let owner = window.owningApplication, owner.processID != getpid(),
        let app = NSRunningApplication(processIdentifier: owner.processID),
        app.activationPolicy == .regular, let launched = app.launchDate,
        WindowPrivacy.allows(
          application: owner.applicationName, bundleID: owner.bundleIdentifier, hidden: app.isHidden)
      else { return nil }
      // Keep the same live window across Oriel restarts without granting
      // by title, app name, PID alone, or a window number from a previous boot.
      let id =
        "\(bootSession)/\(owner.processID)/\(launched.timeIntervalSince1970.bitPattern)/\(window.windowID)"
      let title = [owner.applicationName, window.title ?? ""].filter { !$0.isEmpty }.joined(
        separator: " · ")
      return (
        WindowEntry(
          id: id, title: String(title.prefix(256)), applicationName: owner.applicationName,
          bundleID: owner.bundleIdentifier), window)
    }.sorted { ($0.0.title, $0.0.id) < ($1.0.title, $1.0.id) }
  }

  func windows() async throws -> [WindowEntry] { try await inventory().map(\.0) }

  func capture(_ id: String) async throws -> SCWindow {
    guard let window = try await inventory().first(where: { $0.0.id == id })?.1 else {
      throw SharingError.unavailable
    }
    return window
  }

  func preview(_ id: String) async throws -> Data {
    guard let window = try await inventory().first(where: { $0.0.id == id })?.1 else {
      throw SharingError.unavailable
    }
    let config = SCStreamConfiguration()
    let scale = min(1, 320 / max(window.frame.width, window.frame.height))
    config.width = max(1, Int(window.frame.width * scale))
    config.height = max(1, Int(window.frame.height * scale))
    config.showsCursor = false
    config.ignoreShadowsSingleWindow = true
    if #available(macOS 14.2, *) { config.includeChildWindows = false }
    let filter = SCContentFilter(desktopIndependentWindow: window)
    let image = try await SCScreenshotManager.captureImage(
      contentFilter: filter, configuration: config)
    guard
      let jpeg = NSBitmapImageRep(cgImage: image).representation(
        using: .jpeg, properties: [.compressionFactor: 0.65])
    else { throw SharingError.unavailable }
    return jpeg
  }
}
