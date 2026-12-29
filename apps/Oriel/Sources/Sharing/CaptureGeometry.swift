import AppKit
import CoreGraphics
import CoreMedia

/// Converts source window geometry into the even pixel dimensions expected by
/// ScreenCaptureKit while preserving aspect ratio inside the capture limits.
enum CaptureGeometry {
  static func verifiedFrame(ax: CGRect?, live: CGRect?, picture: CGSize?) -> CGRect? {
    guard let ax, ax == live, !ax.isEmpty, picture == nil || picture == ax.size else { return nil }
    return ax
  }

  // SCStreamFrameInfo.displayTime and mach_absolute_time share the host clock.
  static func hostMicros(_ ticks: UInt64 = mach_absolute_time()) -> Int64 {
    CMTimeConvertScale(CMClockMakeHostTimeFromSystemUnits(ticks), timescale: 1_000_000,
                       method: .roundTowardZero).value
  }

  static func pictureStamp(
    displayTime: UInt64?, screen: CGRect?, content: CGRect?, expected: CGSize,
    contentScale: CGFloat? = nil
  ) -> Int64 {
    guard let displayTime, displayTime > 0, displayTime <= mach_absolute_time(),
      let content, !content.isEmpty, abs(content.minX) < 1, abs(content.minY) < 1
    else { return 0 }
    if let screen {
      guard screen.size == expected else { return 0 }
    } else {
      // Some independent-window streams omit screenRect. Content is in surface points.
      guard let scale = contentScale, scale.isFinite, scale > 0,
        abs(content.width / scale - expected.width) < 1,
        abs(content.height / scale - expected.height) < 1 else { return 0 }
    }
    return hostMicros(displayTime)
  }

  static func pointer(_ x: Double, _ y: Double, in frame: CGRect) -> CGPoint? {
    guard frame.width >= 1, frame.height >= 1 else { return nil }
    return CGPoint(
      x: min(frame.maxX - 1, frame.minX + x * frame.width),
      y: min(frame.maxY - 1, frame.minY + y * frame.height))
  }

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
