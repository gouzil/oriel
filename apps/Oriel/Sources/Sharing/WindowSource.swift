import AppKit
import ApplicationServices
import Darwin
import ScreenCaptureKit

struct AXWindowCandidate: Equatable {
  let windowID: CGWindowID?
  let title: String
  let frame: CGRect?
}

enum AXWindowMatcher {
  private static let tolerance: CGFloat = 2.0

  /// Selects one AX window without PID-only, title-only or first-window fallbacks.
  static func bestMatch(
    targetWindowID: CGWindowID, targetTitle: String, targetFrame: CGRect,
    candidates: [AXWindowCandidate]
  ) -> Int? {
    let idMatches = candidates.indices.filter { candidates[$0].windowID == targetWindowID }
    if !idMatches.isEmpty {
      if idMatches.count == 1 { return idMatches[0] }
      // Duplicate window IDs are only disambiguated by a unique exact title and frame.
      let refined = idMatches.filter {
        titleMatches(candidates[$0].title, targetTitle)
          && frameMatches(candidates[$0].frame, targetFrame)
      }
      return refined.count == 1 ? refined[0] : nil
    }
    // A candidate with a different known window ID is a different window; only
    // candidates whose ID could not be read may fall back to geometry, and then
    // the title must agree too so a sibling window cannot be bound by position.
    let frameMatched = candidates.indices.filter {
      candidates[$0].windowID == nil
        && titleMatches(candidates[$0].title, targetTitle)
        && frameMatches(candidates[$0].frame, targetFrame)
    }
    return frameMatched.count == 1 ? frameMatched[0] : nil
  }

  private static func titleMatches(_ lhs: String, _ rhs: String) -> Bool {
    lhs.trimmingCharacters(in: .whitespacesAndNewlines)
      == rhs.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private static func frameMatches(_ candidate: CGRect?, _ target: CGRect) -> Bool {
    guard let candidate else { return false }
    return abs(candidate.minX - target.minX) <= tolerance
      && abs(candidate.minY - target.minY) <= tolerance
      && abs(candidate.width - target.width) <= tolerance
      && abs(candidate.height - target.height) <= tolerance
  }
}

extension WindowControlAction {
  var requiresSourceFocus: Bool {
    switch self {
    case .click, .scrollUp, .scrollDown: false
    default: true
    }
  }
}

/// Search only the granted window when application hit testing returns a sibling.
/// Reject overlapping candidates and incomplete searches.
enum ScrollTarget {
  static func unique<Node>(
    in window: Node, at point: CGPoint, bounds: (Node) -> CGRect?,
    isArea: (Node) -> Bool, children: (Node) -> [Node]?
  ) -> Node? {
    var pending = [window]
    var match: Node?
    for _ in 0..<256 {
      guard let node = pending.popLast() else { return match }
      if let frame = bounds(node), !frame.contains(point) { continue }
      if isArea(node) {
        guard match == nil, bounds(node)?.contains(point) == true else { return nil }
        match = node
      }
      if let items = children(node) {
        guard items.count <= 256 - pending.count else { return nil }
        pending.append(contentsOf: items)
      }
    }
    return nil
  }
}

/// Decides whether the target is the first layer-0 window at a point in the
/// on-screen window list. Oriel's own windows are ignored so its panel or
/// viewer can overlap the shared window without counting as occlusion.
enum WindowOcclusion {
  static func isTop(
    at point: CGPoint, window: CGWindowID, pid: pid_t, ownPID: pid_t,
    rows: [[String: Any]]
  ) -> Bool {
    for row in rows {
      guard (row[kCGWindowLayer as String] as? Int ?? 0) == 0,
        let dictionary = row[kCGWindowBounds as String] as? NSDictionary,
        let frame = CGRect(dictionaryRepresentation: dictionary),
        frame.contains(point) else { continue }
      if (row[kCGWindowOwnerPID as String] as? pid_t) == ownPID { continue }
      return (row[kCGWindowNumber as String] as? CGWindowID) == window
        && (row[kCGWindowOwnerPID as String] as? pid_t) == pid
    }
    return false
  }
}

/// Roles whose primary activation is AXPress. Text fields, web areas and
/// static content still use a routed pointer click so the caret and selection
/// land at the clicked position instead of being activated at the end.
enum AXPressPolicy {
  private static let pressableRoles: Set<String> = [
    kAXButtonRole, kAXCheckBoxRole, kAXRadioButtonRole, kAXPopUpButtonRole,
    kAXMenuButtonRole, kAXMenuItemRole, kAXMenuBarItemRole, kAXDisclosureTriangleRole,
    "AXLink", "AXSwitch",
  ]

  static func isPressable(_ role: String?) -> Bool {
    guard let role else { return false }
    return pressableRoles.contains(role)
  }
}

/// Builds pointer events that name their target window. `CGEvent.postToPid`
/// bypasses WindowServer routing, so a plain event arrives without a window
/// number and AppKit discards it. NSEvent carries the window number for mouse
/// events (and WebKit accepts synthesized events on an inactive window); scroll
/// events are built directly and set the same CGEvent field.
nonisolated enum RoutedPointerEvents {
  /// CGEvent field 51 is the window number that `NSEvent(cgEvent:)` exposes as
  /// `windowNumber`; CoreGraphics has no public `CGEventField` case for it.
  static let windowNumberField = CGEventField(rawValue: 51)!

  // AppKit stores the window-relative offset separately. A foreign window
  // cannot be resolved here, and changing the window field on a proxy NSEvent
  // can leave its original AppKit window attached.
  private typealias SetLocation = @convention(c) (CGEvent, CGPoint) -> Void
  private static let setLocal: SetLocation? = {
    guard let handle = UnsafeMutableRawPointer(bitPattern: -2),
      let symbol = dlsym(handle, "CGEventSetWindowLocation") else { return nil }
    return unsafeBitCast(symbol, to: SetLocation.self)
  }()

  @MainActor static func mouse(
    _ type: NSEvent.EventType, at point: CGPoint, window: CGWindowID,
    frame: CGRect, clickCount: Int, pressure: Float, useWindowOffset: Bool = true
  ) -> CGEvent? {
    guard frame.contains(point) else { return nil }
    let local = CGPoint(x: point.x - frame.minX, y: frame.maxY - point.y)
    let resolved = NSApp?.window(withWindowNumber: Int(window))
    guard
      let event = NSEvent.mouseEvent(
        with: type, location: local, modifierFlags: [],
        timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: Int(window), context: nil, eventNumber: 0,
        clickCount: clickCount, pressure: pressure),
      let cg = event.cgEvent
    else { return nil }
    if useWindowOffset, let setLocal {
      cg.location = point
      setLocal(cg, CGPoint(x: local.x, y: point.y - frame.minY))
    } else {
      guard let resolved, event.window === resolved, cg.location == point,
        NSEvent(cgEvent: cg)?.locationInWindow == local else { return nil }
    }
    setWindow(cg, window)
    cg.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window))
    cg.setIntegerValueField(
      .mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(window))
    return cg
  }

  static func scroll(
    _ action: WindowControlAction, at point: CGPoint, window: CGWindowID, frame: CGRect
  ) -> CGEvent? {
    guard frame.contains(point), let setLocal, let source = CGEventSource(stateID: .privateState),
      let event = CGEvent(
        scrollWheelEvent2Source: source, units: .line, wheelCount: 1,
        wheel1: action == .scrollUp ? 2 : -2, wheel2: 0, wheel3: 0)
    else { return nil }
    event.location = point
    setLocal(event, CGPoint(x: point.x - frame.minX, y: point.y - frame.minY))
    // Scroll events accept the window number field but ignore the mouse
    // window-under-pointer fields, so field 51 is the routing value here.
    setWindow(event, window)
    return event
  }

  static func setWindow(_ event: CGEvent, _ window: CGWindowID) {
    event.setIntegerValueField(windowNumberField, value: Int64(window))
  }
}

private typealias AXWindowIDFunction = @convention(c) (
  AXUIElement, UnsafeMutablePointer<CGWindowID>
) -> AXError

// Resolved lazily on first control resolution; unavailable on systems without the symbol.
private let axWindowIDFunction: AXWindowIDFunction? = {
  guard let handle = UnsafeMutableRawPointer(bitPattern: -2),
    let symbol = dlsym(handle, "_AXUIElementGetWindow") else { return nil }
  return unsafeBitCast(symbol, to: AXWindowIDFunction.self)
}()

@MainActor
protocol WindowSource {
  var permissions: Permissions { get }
  func windows() async throws -> [WindowEntry]
  func preview(_ id: String) async throws -> Data
  /// Resolves the live ScreenCaptureKit window for streaming. Sources that
  /// cannot capture (test fixtures) throw `.unavailable`.
  func capture(_ id: String) async throws -> SCWindow
  func prepareControl(_ id: String) async throws
  func controlAvailability(_ id: String) async -> WindowControlAvailability
  func windowAvailability(_ id: String) async -> WindowControlAvailability
  func performControl(_ event: WindowControlEvent) async -> WindowControlResult
}

extension WindowSource {
  func capture(_ id: String) async throws -> SCWindow { throw SharingError.unavailable }
  func prepareControl(_ id: String) async throws { throw SharingError.unavailable }
  func controlAvailability(_ id: String) async -> WindowControlAvailability {
    .unavailable("此来源不支持窗口控制")
  }
  func windowAvailability(_ id: String) async -> WindowControlAvailability {
    .available
  }
  func performControl(_ event: WindowControlEvent) async -> WindowControlResult {
    WindowControlResult(
      id: event.id, revision: event.revision, sequence: event.sequence,
      outcome: .unavailable, message: "此来源不支持窗口控制")
  }
}

private struct ControlTarget {
  let window: SCWindow
  let application: NSRunningApplication
  let pid: pid_t
  let launched: Date
  let axApplication: AXUIElement
  let witness: AXUIElement
}

@MainActor
final class MacWindows: WindowSource {
  private var known: [String: SCWindow] = [:]
  private var controls: [String: ControlTarget] = [:]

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
    let rows: [(WindowEntry, SCWindow)] = content.windows.compactMap { window -> (WindowEntry, SCWindow)? in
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
    known = Dictionary(rows.map { ($0.0.id, $0.1) }, uniquingKeysWith: { first, _ in first })
    return rows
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

  func prepareControl(_ id: String) async throws {
    _ = try await resolveTarget(id)
  }

  func controlAvailability(_ id: String) async -> WindowControlAvailability {
    guard permissions.accessibility else { return .unavailable("缺少辅助功能权限") }
    do {
      return validate(try await resolveTarget(id))
    } catch {
      return .unavailable(error.localizedDescription)
    }
  }

  func windowAvailability(_ id: String) async -> WindowControlAvailability {
    guard let identity = parseWindowIdentity(id) else {
      return .unavailable("无法确认原窗口")
    }
    if let app = NSRunningApplication(processIdentifier: identity.pid), app.isHidden {
      return .paused("源窗口已隐藏")
    }
    if AXIsProcessTrusted(),
      let target = controls[id],
      (attribute(target.witness, kAXMinimizedAttribute) as? Bool) == true {
      return .paused("源窗口已最小化")
    }
    guard let row = windowRow(identity.windowID) else {
      return .paused("源窗口已关闭")
    }
    guard row[kCGWindowOwnerPID as String] as? pid_t == identity.pid else {
      return .paused("原窗口身份已变化")
    }
    guard row[kCGWindowIsOnscreen as String] as? Bool == true else {
      return .paused("源窗口不在当前桌面")
    }
    return .available
  }

  func performControl(_ event: WindowControlEvent) async -> WindowControlResult {
    if event.action == .focus {
      return result(event, event.focused ? .applied : .paused,
                    event.focused ? "可操作" : "只读 · 接收窗口未聚焦")
    }
    guard permissions.accessibility else {
      return result(event, .unavailable, "缺少辅助功能权限")
    }
    do {
      // Keep grant validation and dispatch on the same main-actor turn.
      let target = try currentTarget(event.id)
      let availability = validate(target)
      guard case .available = availability else {
        return result(event, availability)
      }
      if event.action.requiresSourceFocus && !focused(target) {
        return result(event, .paused, "源机上的目标窗口未聚焦")
      }
      switch event.action {
      case .focus:
        preconditionFailure("handled before target validation")
      case .click:
        return click(event, target)
      case .drag:
        return drag(event, target)
      case .scrollUp, .scrollDown:
        return scroll(event, target)
      case .find:
        return find(event, target)
      case .resize:
        return resize(event, target)
      }
    } catch {
      return result(event, .unavailable, error.localizedDescription)
    }
  }

  private func resolveTarget(_ id: String) async throws -> ControlTarget {
    if controls[id] == nil && known[id] == nil { _ = try await inventory() }
    return try currentTarget(id)
  }

  private func currentTarget(_ id: String) throws -> ControlTarget {
    guard permissions.accessibility else { throw SharingError.unavailable }
    if let cached = controls[id] { return cached }
    guard let window = known[id], let owner = window.owningApplication,
      let app = NSRunningApplication(processIdentifier: owner.processID),
      let launched = app.launchDate else { throw SharingError.unavailable }
    let axApplication = AXUIElementCreateApplication(owner.processID)
    // Bound each synchronous AX query so a busy application cannot stall control checks.
    _ = AXUIElementSetMessagingTimeout(axApplication, 1.5)
    let windows = attribute(axApplication, kAXWindowsAttribute) as? [AXUIElement] ?? []
    guard !windows.isEmpty else { throw SharingError.windowMismatch }
    let title = window.title ?? ""
    let frame = liveFrame(window.windowID) ?? window.frame
    let candidates = windows.map { element in
      AXWindowCandidate(
        windowID: axWindowID(element),
        title: attribute(element, kAXTitleAttribute) as? String ?? "",
        frame: bounds(element))
    }
    guard
      let index = AXWindowMatcher.bestMatch(
        targetWindowID: window.windowID, targetTitle: title, targetFrame: frame,
        candidates: candidates)
    else { throw SharingError.windowMismatch }
    let target = ControlTarget(
      window: window, application: app, pid: owner.processID, launched: launched,
      axApplication: axApplication, witness: windows[index])
    controls[id] = target
    return target
  }

  private func validate(_ target: ControlTarget) -> WindowControlAvailability {
    if target.application.isTerminated || (kill(target.pid, 0) == -1 && errno == ESRCH) {
      return .paused("源应用已退出")
    }
    guard target.application.launchDate == target.launched else {
      return .paused("源应用实例已更换")
    }
    let windows = attribute(target.axApplication, kAXWindowsAttribute) as? [AXUIElement] ?? []
    guard windows.contains(where: { CFEqual($0, target.witness) }) else {
      return .paused("源窗口已关闭")
    }
    // Re-verify the cached AX element still identifies the captured window.
    if let currentID = axWindowID(target.witness), currentID != target.window.windowID {
      return .paused("原窗口身份已变化")
    }
    let hidden =
      target.application.isHidden
      || (attribute(target.axApplication, kAXHiddenAttribute) as? Bool) == true
    if hidden { return .paused("源窗口已隐藏") }
    if (attribute(target.witness, kAXMinimizedAttribute) as? Bool) == true {
      return .paused("源窗口已最小化")
    }
    guard let row = windowRow(target.window.windowID) else {
      return .paused("无法确认仍是原窗口")
    }
    guard row[kCGWindowOwnerPID as String] as? pid_t == target.pid else {
      return .paused("原窗口身份已变化")
    }
    guard row[kCGWindowIsOnscreen as String] as? Bool == true else {
      return .paused("源窗口不在当前桌面")
    }
    return .available
  }

  private func focused(_ target: ControlTarget) -> Bool {
    guard let key = axElement(target.axApplication, kAXFocusedWindowAttribute),
      CFEqual(key, target.witness) else {
      return false
    }
    return true
  }

  private func owns(_ element: AXUIElement, target: ControlTarget) -> Bool {
    var pid: pid_t = 0
    guard AXUIElementGetPid(element, &pid) == .success, pid == target.pid,
      let owner = axElement(element, kAXWindowAttribute), CFEqual(owner, target.witness)
    else { return false }
    return belongs(element, to: target.witness)
  }

  private func click(_ event: WindowControlEvent, _ target: ControlTarget) -> WindowControlResult {
    guard let frame = gestureFrame(event, target) else {
      return result(event, .paused, "无法确认点击窗口或尺寸")
    }
    guard let point = point(event.x, event.y, in: frame) else {
      return result(event, .failed, "点击坐标无效")
    }
    let window = target.window.windowID
    if let element = element(at: point, in: target), owns(element, target: target),
      AXPressPolicy.isPressable(role(element)),
      actionNames(element).contains(kAXPressAction),
      bounds(element)?.contains(point) == true, event.clickCount ?? 1 == 1 {
      guard owns(element, target: target), bounds(element)?.contains(point) == true,
        validGesture(event, target, frame: frame) else {
        return result(event, .paused, "无法确认按钮归属")
      }
      guard AXUIElementPerformAction(element, kAXPressAction as CFString) == .success else {
        return result(event, .failed, "无法确认按钮响应")
      }
      return result(event, .applied, "已点击")
    }
    guard CGPreflightPostEventAccess() else {
      return result(event, .unavailable, "源机缺少事件投递权限")
    }
    guard
      postClick(
        at: point, window: window, frame: frame, clickCount: event.clickCount ?? 1,
        to: target.pid, verify: { validGesture(event, target, frame: frame) })
    else {
      return result(event, .paused, "无法确认点击目标或生成事件")
    }
    return result(event, .applied, "已投递点击")
  }

  private func drag(_ event: WindowControlEvent, _ target: ControlTarget) -> WindowControlResult {
    guard let frame = gestureFrame(event, target) else {
      return result(event, .paused, "无法确认拖动窗口或尺寸")
    }
    guard let start = point(event.x, event.y, in: frame),
      let end = point(event.endX, event.endY, in: frame) else {
      return result(event, .failed, "拖动坐标无效")
    }
    guard topWindow(at: start, matches: target), topWindow(at: end, matches: target) else {
      return result(event, .paused, "源机上的目标窗口被遮挡")
    }
    guard CGPreflightPostEventAccess(),
      postDrag(from: start, to: end, window: target.window.windowID, frame: frame, pid: target.pid,
               verify: { validGesture(event, target, frame: frame) }) else {
      return result(event, .failed, "无法生成拖动事件")
    }
    return result(event, .applied, "已拖动")
  }

  private func scroll(_ event: WindowControlEvent, _ target: ControlTarget) -> WindowControlResult {
    guard let frame = gestureFrame(event, target) else {
      return result(event, .paused, "无法确认滚动窗口或尺寸")
    }
    guard let point = point(event.x, event.y, in: frame) else {
      return result(event, .failed, "滚动坐标无效")
    }
    func verify() -> Bool { validGesture(event, target, frame: frame) }
    if let delivery = scroll(event, target, at: point, verify: verify) {
      return delivery
    }
    // A PID alone cannot distinguish a covering sibling from the granted window.
    guard focused(target), topWindow(at: point, matches: target) else {
      return result(event, .paused, "后台窗口无法确认可滚动区域或不支持定向滚动")
    }
    guard CGPreflightPostEventAccess(),
      postScroll(
        event.action, at: point, window: target.window.windowID, frame: frame, pid: target.pid,
        verify: { verify() && focused(target) && topWindow(at: point, matches: target) })
    else {
      return result(event, .failed, "无法确认滚动目标或生成事件")
    }
    return result(event, .applied, "已投递滚动")
  }

  private func find(_ event: WindowControlEvent, _ target: ControlTarget) -> WindowControlResult {
    guard postKey(3, flags: .maskCommand, to: target.pid) else {
      return result(event, .failed, "无法生成查找快捷键")
    }
    return result(event, .applied, "已发送 ⌘F")
  }

  private func resize(_ event: WindowControlEvent, _ target: ControlTarget) -> WindowControlResult {
    guard let width = event.width, let height = event.height,
      width.isFinite, height.isFinite,
      (240...4096).contains(width), (160...4096).contains(height) else {
      return result(event, .failed, "窗口尺寸无效")
    }
    var size = CGSize(width: width, height: height)
    guard let value = AXValueCreate(.cgSize, &size),
      AXUIElementSetAttributeValue(target.witness, kAXSizeAttribute as CFString, value) == .success
    else {
      return result(event, .failed, "此窗口不支持调整尺寸")
    }
    let actual = bounds(target.witness)?.size ?? size
    return result(event, .applied, "窗口尺寸已同步", width: actual.width, height: actual.height)
  }

  private func result(
    _ event: WindowControlEvent, _ outcome: WindowControlOutcome, _ message: String,
    width: Double? = nil, height: Double? = nil
  ) -> WindowControlResult {
    WindowControlResult(
      id: event.id, revision: event.revision, sequence: event.sequence,
      outcome: outcome, message: message, width: width, height: height)
  }

  private func result(
    _ event: WindowControlEvent, _ availability: WindowControlAvailability
  ) -> WindowControlResult {
    switch availability {
    case .available:
      result(event, .applied, "可操作")
    case .paused(let message):
      result(event, .paused, message)
    case .unavailable(let message):
      result(event, .unavailable, message)
    }
  }

  private func gestureFrame(_ event: WindowControlEvent, _ target: ControlTarget) -> CGRect? {
    let id = target.window.windowID
    guard axWindowID(target.witness) == id else { return nil }
    return CaptureGeometry.verifiedFrame(
      ax: bounds(target.witness), live: liveFrame(id), picture: event.pictureSize)
  }

  private func validGesture(_ event: WindowControlEvent, _ target: ControlTarget, frame: CGRect) -> Bool {
    guard permissions.accessibility, case .available = validate(target),
      !event.action.requiresSourceFocus || focused(target) else { return false }
    return gestureFrame(event, target) == frame
  }

  private func point(_ x: Double?, _ y: Double?, in frame: CGRect) -> CGPoint? {
    guard let x, let y, x.isFinite, y.isFinite, (0...1).contains(x), (0...1).contains(y) else { return nil }
    return CaptureGeometry.pointer(x, y, in: frame)
  }

  private func windowRow(_ id: CGWindowID) -> [String: Any]? {
    (CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]])?.first {
      ($0[kCGWindowNumber as String] as? CGWindowID) == id
    }
  }

  private func liveFrame(_ id: CGWindowID) -> CGRect? {
    guard let row = windowRow(id),
      let dictionary = row[kCGWindowBounds as String] as? NSDictionary,
      let frame = CGRect(dictionaryRepresentation: dictionary) else { return nil }
    return frame
  }

  private func axWindowID(_ element: AXUIElement) -> CGWindowID? {
    guard let function = axWindowIDFunction else { return nil }
    var windowID: CGWindowID = 0
    guard function(element, &windowID) == .success else { return nil }
    return windowID
  }

  private func parseWindowIdentity(_ id: String) -> (pid: pid_t, windowID: CGWindowID)? {
    let parts = id.split(separator: "/")
    guard parts.count == 4, let pid = Int32(parts[1]), let windowID = UInt32(parts[3]) else {
      return nil
    }
    return (pid, CGWindowID(windowID))
  }

  private func topWindow(at point: CGPoint, matches target: ControlTarget) -> Bool {
    let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
    guard let rows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
      return false
    }
    return WindowOcclusion.isTop(
      at: point, window: target.window.windowID, pid: target.pid, ownPID: getpid(), rows: rows)
  }

  private func element(at point: CGPoint, in target: ControlTarget) -> AXUIElement? {
    var element: AXUIElement?
    guard AXUIElementCopyElementAtPosition(
      target.axApplication, Float(point.x), Float(point.y), &element) == .success else { return nil }
    return element
  }

  private func belongs(_ element: AXUIElement, to window: AXUIElement) -> Bool {
    var current: AXUIElement? = element
    for _ in 0..<64 {
      guard let value = current else { return false }
      if CFEqual(value, window) { return true }
      current = axElement(value, kAXParentAttribute)
    }
    return false
  }

  private func actionNames(_ element: AXUIElement) -> [String] {
    var names: CFArray?
    guard AXUIElementCopyActionNames(element, &names) == .success else { return [] }
    return (names as? [String]) ?? []
  }

  private func scroll(
    _ event: WindowControlEvent, _ target: ControlTarget, at point: CGPoint, verify: () -> Bool
  ) -> WindowControlResult? {
    let action = event.action
    let area: AXUIElement?
    if let hit = element(at: point, in: target), owns(hit, target: target),
      let enclosing = scrollArea(containing: hit, in: target.witness) {
      area = enclosing
    } else {
      area = ScrollTarget.unique(
        in: target.witness, at: point, bounds: bounds,
        isArea: { role($0) == kAXScrollAreaRole },
        children: { attribute($0, kAXChildrenAttribute) as? [AXUIElement] })
    }
    guard let area else { return nil }
    // A timeout can mean the app already scrolled. Never retry an attempted action.
    let uncertain = result(event, .failed, "无法确认滚动响应")
    func validArea() -> Bool {
      owns(area, target: target) && bounds(area)?.contains(point) == true && verify()
    }
    let name = action == .scrollUp ? "AXScrollUpByPage" : "AXScrollDownByPage"
    if actionNames(area).contains(name) {
      guard validArea(), AXUIElementPerformAction(area, name as CFString) == .success else {
        return uncertain
      }
    } else {
      guard let bar = axElement(area, kAXVerticalScrollBarAttribute),
        role(bar) == kAXScrollBarRole, owns(bar, target: target), belongs(bar, to: area),
        let current = attribute(bar, kAXValueAttribute) as? Double, (0...1).contains(current)
      else { return nil }
      let next = min(1, max(0, current + (action == .scrollUp ? -0.15 : 0.15)))
      guard validArea(),
        AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, NSNumber(value: next))
          == .success else { return uncertain }
    }
    return result(event, .applied, action == .scrollUp ? "已向上滚动" : "已向下滚动")
  }

  private func scrollArea(containing element: AXUIElement, in window: AXUIElement) -> AXUIElement? {
    var current: AXUIElement? = element
    for _ in 0..<64 {
      guard let value = current else { return nil }
      if CFEqual(value, window) { return nil }
      if role(value) == kAXScrollAreaRole, belongs(value, to: window) { return value }
      current = axElement(value, kAXParentAttribute)
    }
    return nil
  }

  private func role(_ element: AXUIElement) -> String? {
    attribute(element, kAXRoleAttribute) as? String
  }

  private func postClick(
    at point: CGPoint, window: CGWindowID, frame: CGRect, clickCount: Int, to pid: pid_t, verify: () -> Bool
  ) -> Bool {
    let count = min(3, max(1, clickCount))
    guard
      let down = RoutedPointerEvents.mouse(
        .leftMouseDown, at: point, window: window, frame: frame, clickCount: count, pressure: 1),
      let up = RoutedPointerEvents.mouse(
        .leftMouseUp, at: point, window: window, frame: frame, clickCount: count, pressure: 0)
    else { return false }
    guard verify() else { return false }
    down.postToPid(pid)
    up.postToPid(pid)
    return true
  }

  private func postDrag(
    from start: CGPoint, to end: CGPoint, window: CGWindowID, frame: CGRect, pid: pid_t, verify: () -> Bool
  ) -> Bool {
    guard
      let down = RoutedPointerEvents.mouse(
        .leftMouseDown, at: start, window: window, frame: frame, clickCount: 1, pressure: 1),
      let up = RoutedPointerEvents.mouse(
        .leftMouseUp, at: end, window: window, frame: frame, clickCount: 1, pressure: 0)
    else { return false }
    var events: [CGEvent] = [down]
    for step in 1...8 {
      let progress = CGFloat(step) / 8
      let point = CGPoint(
        x: start.x + (end.x - start.x) * progress, y: start.y + (end.y - start.y) * progress)
      guard
        let drag = RoutedPointerEvents.mouse(
          .leftMouseDragged, at: point, window: window, frame: frame, clickCount: 1, pressure: 1)
      else { return false }
      events.append(drag)
    }
    events.append(up)
    guard verify() else { return false }
    for event in events { event.postToPid(pid) }
    return true
  }

  private func postScroll(
    _ action: WindowControlAction, at point: CGPoint, window: CGWindowID, frame: CGRect, pid: pid_t, verify: () -> Bool
  ) -> Bool {
    guard let event = RoutedPointerEvents.scroll(action, at: point, window: window, frame: frame) else {
      return false
    }
    guard verify() else { return false }
    event.postToPid(pid)
    return true
  }

  private func postKey(_ code: CGKeyCode, flags: CGEventFlags, to pid: pid_t) -> Bool {
    guard let source = CGEventSource(stateID: .privateState),
      let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
      let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false)
    else { return false }
    down.flags = flags
    up.flags = flags
    down.postToPid(pid)
    up.postToPid(pid)
    return true
  }
}

func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
  var result: CFTypeRef?
  guard AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success else {
    return nil
  }
  return result
}

func axElement(_ element: AXUIElement, _ name: String) -> AXUIElement? {
  guard let value = attribute(element, name), CFGetTypeID(value) == AXUIElementGetTypeID() else {
    return nil
  }
  return (value as! AXUIElement)
}

func bounds(_ window: AXUIElement) -> CGRect? {
  guard let position = attribute(window, kAXPositionAttribute),
    let size = attribute(window, kAXSizeAttribute),
    CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID()
  else { return nil }
  var point = CGPoint.zero
  var extent = CGSize.zero
  guard AXValueGetValue(position as! AXValue, .cgPoint, &point),
    AXValueGetValue(size as! AXValue, .cgSize, &extent) else { return nil }
  return CGRect(origin: point, size: extent)
}
