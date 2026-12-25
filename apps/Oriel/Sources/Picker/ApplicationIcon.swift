import AppKit
import SwiftUI

/// Resolves the owning application's icon from the bundle identifier announced
/// in the access snapshot. Results are cached because the picker re-evaluates
/// rows while searching; applications missing on this Mac fall back to the
/// system's neutral application icon instead of a synthetic letter avatar.
@MainActor
enum ApplicationIcon {
  private static var cache: [String: NSImage] = [:]
  private static let placeholder: NSImage = NSWorkspace.shared.icon(for: .applicationBundle)

  static var placeholderImage: NSImage { placeholder }

  static func image(for entry: WindowEntry) -> NSImage {
    guard let bundleID = normalized(entry.bundleID) else { return placeholder }
    if let cached = cache[bundleID] { return cached }
    // Misses are not cached so installing an app while Oriel runs picks it up.
    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
      return placeholder
    }
    let image = NSWorkspace.shared.icon(forFile: url.path)
    cache[bundleID] = image
    return image
  }

  private static func normalized(_ bundleID: String?) -> String? {
    guard let bundleID else { return nil }
    let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }
}

/// Native application icon for a window row. App icons carry their own shape
/// and shadow, so they are drawn as-is rather than clipped to a badge.
struct ApplicationIconView: View {
  let entry: WindowEntry
  var size: CGFloat = 32

  var body: some View {
    Image(nsImage: ApplicationIcon.image(for: entry))
      .resizable()
      .interpolation(.high)
      .frame(width: size, height: size)
      .accessibilityHidden(true)
  }
}
