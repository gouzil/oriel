import Foundation

enum WindowControlAction: String, Codable {
  case focus
  case click
  case drag
  case scrollUp
  case scrollDown
  case find
  case resize
}

struct WindowControlEvent: Codable, Equatable {
  let id: String
  let revision: UInt64
  let sequence: UInt64
  let action: WindowControlAction
  let focused: Bool
  var x: Double?
  var y: Double?
  var endX: Double?
  var endY: Double?
  var width: Double?
  var height: Double?
  /// Pointer click state (1 = single click, 2 = double click, ...).
  var clickCount: Int?
  var pictureSize: CGSize?
  var pictureMicros: Int64?

  func matchesPicture(since start: Int64) -> Bool {
    guard let pictureMicros else { return pictureSize == nil }  // Legacy receiver.
    return pictureMicros > start && pictureMicros <= CaptureGeometry.hostMicros()
  }
}

enum WindowControlOutcome: String, Codable {
  case applied
  case denied
  case unavailable
  case paused
  case failed
}

struct WindowControlResult: Codable, Equatable {
  let id: String
  let revision: UInt64
  let sequence: UInt64
  let outcome: WindowControlOutcome
  let message: String
  var width: Double?
  var height: Double?
}

extension WindowControlResult {
  private static let focusPauseMessage = "接收窗口未聚焦"

  /// The message with a single leading "只读 · " status prefix removed.
  var readOnlyDetail: String {
    let prefix = "只读 · "
    return message.hasPrefix(prefix) ? String(message.dropFirst(prefix.count)) : message
  }

  /// The expected pause while the receiver window is not focused. It is a
  /// prompt to activate the window, not a control failure.
  var isFocusPause: Bool {
    outcome != .applied && readOnlyDetail == Self.focusPauseMessage
  }

  /// A control failure other than the expected focus pause.
  var isRealFailure: Bool {
    outcome != .applied && !isFocusPause
  }
}

struct ViewerControlState: Equatable {
  var authorized = false
  var requested = false
  var canRequest = false
  var status: WindowControlResult?
}

enum WindowControlAvailability: Equatable {
  case available
  case paused(String)
  case unavailable(String)
}

struct WindowControlState {
  private(set) var lastSequence: UInt64 = 0
  private(set) var focused = false

  mutating func reset() {
    lastSequence = 0
    focused = false
  }

  mutating func accept(_ event: WindowControlEvent) -> WindowControlResult? {
    guard event.sequence > lastSequence else {
      return rejection(event, .denied, "控制事件序号过期")
    }
    lastSequence = event.sequence
    if event.action == .focus {
      focused = event.focused
      return nil
    }
    guard focused, event.focused else {
      return rejection(event, .paused, "只读 · 接收窗口未聚焦")
    }
    return nil
  }

  private func rejection(
    _ event: WindowControlEvent, _ outcome: WindowControlOutcome, _ message: String
  ) -> WindowControlResult {
    WindowControlResult(
      id: event.id, revision: event.revision, sequence: event.sequence,
      outcome: outcome, message: message)
  }
}

/// Control permission is valid from the access revision that granted it until
/// it is revoked. Unrelated access changes (window titles, other grants) bump
/// the global revision but must not invalidate still-granted control.
enum ControlEventPolicy {
  static func accepts(revision: UInt64, grantRevision: UInt64?) -> Bool {
    guard let grantRevision else { return false }
    return revision >= grantRevision
  }
}

struct ViewerControlFeedback {
  private(set) var status: WindowControlResult?
  private var ignoredThrough: UInt64 = 0

  mutating func begin(after sequence: UInt64) {
    ignoredThrough = max(ignoredThrough, sequence)
    if let status, status.sequence != 0 { self.status = nil }
  }

  mutating func receive(_ result: WindowControlResult) -> Bool {
    if result.sequence == 0 {
      // Older sources periodically report availability even after a failed gesture.
      if let status, status.sequence != 0, status.isRealFailure, !result.isRealFailure {
        return false
      }
    } else {
      guard result.sequence > ignoredThrough else { return false }
      ignoredThrough = result.sequence
    }
    status = result
    return true
  }
}

enum ControlResultPolicy {
  /// An authorized window accepts results from the grant revision onward.
  /// Read-only availability statuses carry no grant and are informational.
  static func accepts(revision: UInt64, grantRevision: UInt64?, authorized: Bool) -> Bool {
    guard authorized else { return true }
    return ControlEventPolicy.accepts(revision: revision, grantRevision: grantRevision)
  }

  /// The source gate rejected a gesture because it thinks the receiver window
  /// lost focus while we know it is focused (for example during activation).
  static func needsFocusResync(
    _ result: WindowControlResult, viewerFocused: Bool, authorized: Bool, lastFocusSent: Bool?
  ) -> Bool {
    authorized && viewerFocused && result.isFocusPause && lastFocusSent != true
  }
}

struct ReconnectBackoff {
  private(set) var delayMilliseconds: UInt64 = 250

  mutating func reset() {
    delayMilliseconds = 250
  }

  mutating func next() -> UInt64 {
    let current = delayMilliseconds
    delayMilliseconds = min(5000, max(250, delayMilliseconds * 2))
    return current
  }
}
