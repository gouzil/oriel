import AppKit
import CoreGraphics

/// Converts source window geometry into the even pixel dimensions expected by
/// ScreenCaptureKit while preserving aspect ratio inside the capture limits.
enum CaptureGeometry {
  static let maxPixels = CGSize(width: 2560, height: 1600)
  static let minPixels = CGSize(width: 320, height: 200)

  /// Returns the capture pixel size for a window of `windowPoints` on a
  /// display with `backingScale`, or `nil` for invalid geometry.
  static func pixelSize(
    windowPoints: CGSize, backingScale: CGFloat
  ) -> (width: Int, height: Int)? {
    let pointsWidth = windowPoints.width
    let pointsHeight = windowPoints.height
    guard pointsWidth.isFinite, pointsHeight.isFinite,
      pointsWidth > 0, pointsHeight > 0,
      backingScale.isFinite, backingScale > 0
    else { return nil }

    let nativeWidth = pointsWidth * backingScale
    let nativeHeight = pointsHeight * backingScale
    guard nativeWidth.isFinite, nativeHeight.isFinite else { return nil }

    let fitScale = min(
      1, maxPixels.width / nativeWidth, maxPixels.height / nativeHeight)
    var width = nativeWidth * fitScale
    var height = nativeHeight * fitScale
    let minScale = max(1, minPixels.width / width, minPixels.height / height)
    width *= minScale
    height *= minScale

    // Aspect ratios outside the feasible range cannot meet both limits at
    // once; keep the ratio and the maximum capture size instead of clamping
    // the axes independently.
    if width > maxPixels.width || height > maxPixels.height {
      let capScale = min(maxPixels.width / width, maxPixels.height / height)
      width *= capScale
      height *= capScale
    }
    guard width.isFinite, height.isFinite else { return nil }

    return (
      width: max(2, Int((width / 2).rounded()) * 2),
      height: max(2, Int((height / 2).rounded()) * 2)
    )
  }

  /// Returns the backing scale of the screen showing `frame` most fully.
  /// `frame` uses the top-left global coordinates of `SCWindow` and
  /// `CGWindowList`, while `NSScreen` uses bottom-left coordinates.
  @MainActor static func backingScale(for frame: CGRect) -> CGFloat {
    let fallback = NSScreen.main?.backingScaleFactor ?? 2
    guard frame.origin.x.isFinite, frame.origin.y.isFinite,
      frame.width.isFinite, frame.height.isFinite,
      frame.width > 0, frame.height > 0
    else { return fallback }

    let screenTop = NSScreen.screens.first?.frame.maxY ?? 0
    let appKitFrame = CGRect(
      x: frame.minX, y: screenTop - frame.maxY,
      width: frame.width, height: frame.height)
    var bestScreen: NSScreen?
    var bestOverlap: CGFloat = 0
    for screen in NSScreen.screens {
      let overlap = screen.frame.intersection(appKitFrame)
      guard !overlap.isNull, !overlap.isEmpty else { continue }
      let area = overlap.width * overlap.height
      if area > bestOverlap {
        bestOverlap = area
        bestScreen = screen
      }
    }
    return bestScreen?.backingScaleFactor ?? fallback
  }
}
