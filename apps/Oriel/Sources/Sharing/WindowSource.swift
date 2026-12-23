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
      let target = try await resolveTarget(event.id)
      let availability = validate(target)
      guard case .available = availability else {
        return result(event, availability)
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
    if let cached = controls[id] { return cached }
    guard permissions.accessibility else { throw SharingError.unavailable }
    if known[id] == nil { _ = try await inventory() }
    guard let window = known[id], let owner = window.owningApplication,
      let app = NSRunningApplication(processIdentifier: owner.processID),
      let launched = app.launchDate else { throw SharingError.unavailable }
    let axApplication = AXUIElementCreateApplication(owner.processID)
    let windows = attribute(axApplication, kAXWindowsAttribute) as? [AXUIElement] ?? []
    let title = window.title ?? ""
    let matches = windows.filter {
      (attribute($0, kAXTitleAttribute) as? String ?? "") == title && bounds($0) == window.frame
    }
    guard matches.count == 1 else {
      throw SharingError.invalidMessage
    }
    let target = ControlTarget(
      window: window, application: app, pid: owner.processID, launched: launched,
      axApplication: axApplication, witness: matches[0])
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
    guard let key = axElement(target.axApplication, kAXFocusedWindowAttribute),
      CFEqual(key, target.witness) else {
      return .paused("所选窗口不是源应用的键盘目标")
    }
    return .available
  }

  private func click(_ event: WindowControlEvent, _ target: ControlTarget) -> WindowControlResult {
    guard let point = point(event.x, event.y, in: target) else {
      return result(event, .failed, "点击坐标无效")
    }
    guard topWindow(at: point, matches: target) else {
      return result(event, .paused, "目标窗口在该位置被遮挡")
    }
    if let element = element(at: point, in: target), belongs(element, to: target.witness),
      actionNames(element).contains(kAXPressAction),
      AXUIElementPerformAction(element, kAXPressAction as CFString) == .success {
      return result(event, .applied, "已点击")
    }
    guard postMouse(.click, at: point, to: target.pid) else {
      return result(event, .failed, "无法生成点击事件")
    }
    return result(event, .applied, "已点击")
  }

  private func drag(_ event: WindowControlEvent, _ target: ControlTarget) -> WindowControlResult {
    guard let start = point(event.x, event.y, in: target),
      let end = point(event.endX, event.endY, in: target) else {
      return result(event, .failed, "拖动坐标无效")
    }
    guard topWindow(at: start, matches: target), topWindow(at: end, matches: target) else {
      return result(event, .paused, "目标窗口在该位置被遮挡")
    }
    guard postDrag(from: start, to: end, pid: target.pid) else {
      return result(event, .failed, "无法生成拖动事件")
    }
    return result(event, .applied, "已拖动")
  }

  private func scroll(_ event: WindowControlEvent, _ target: ControlTarget) -> WindowControlResult {
    guard let point = point(event.x, event.y, in: target) else {
      return result(event, .failed, "滚动坐标无效")
    }
    guard topWindow(at: point, matches: target) else {
      return result(event, .paused, "目标窗口在该位置被遮挡")
    }
    if let delivery = scroll(target.witness, action: event.action) {
      return result(event, .applied, delivery)
    }
    guard postScroll(event.action, at: point, pid: target.pid) else {
      return result(event, .failed, "无法生成滚动事件")
    }
    return result(event, .applied, "已滚动")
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

  private func point(_ x: Double?, _ y: Double?, in target: ControlTarget) -> CGPoint? {
    guard let x, let y, x.isFinite, y.isFinite, (0...1).contains(x), (0...1).contains(y),
      let frame = bounds(target.witness) else { return nil }
    return CGPoint(x: frame.minX + x * frame.width, y: frame.minY + y * frame.height)
  }

  private func windowRow(_ id: CGWindowID) -> [String: Any]? {
    (CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]])?.first {
      ($0[kCGWindowNumber as String] as? CGWindowID) == id
    }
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
    for row in rows {
      guard (row[kCGWindowLayer as String] as? Int ?? 0) == 0,
        let dictionary = row[kCGWindowBounds as String] as? NSDictionary,
        let frame = CGRect(dictionaryRepresentation: dictionary),
        frame.contains(point) else { continue }
      return (row[kCGWindowNumber as String] as? CGWindowID) == target.window.windowID
        && (row[kCGWindowOwnerPID as String] as? pid_t) == target.pid
    }
    return false
  }

  private func element(at point: CGPoint, in target: ControlTarget) -> AXUIElement? {
    var element: AXUIElement?
    guard AXUIElementCopyElementAtPosition(
      target.axApplication, Float(point.x), Float(point.y), &element) == .success else { return nil }
    return element
  }

  private func belongs(_ element: AXUIElement, to window: AXUIElement) -> Bool {
    var current: AXUIElement? = element
    for _ in 0..<32 {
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

  private func scroll(_ window: AXUIElement, action: WindowControlAction) -> String? {
    guard let area = find(window, where: { role($0) == kAXScrollAreaRole }) else { return nil }
    let name = action == .scrollUp ? "AXScrollUpByPage" : "AXScrollDownByPage"
    if actionNames(area).contains(name),
      AXUIElementPerformAction(area, name as CFString) == .success {
      return action == .scrollUp ? "已向上滚动" : "已向下滚动"
    }
    guard
      let bar = find(area, where: {
        guard role($0) == kAXScrollBarRole else { return false }
        return (attribute($0, kAXOrientationAttribute) as? String) == "AXVerticalOrientation"
      }),
      let current = attribute(bar, kAXValueAttribute) as? Double
    else { return nil }
    let next = min(1, max(0, current + (action == .scrollUp ? -0.15 : 0.15)))
    guard
      AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, NSNumber(value: next))
        == .success
    else { return nil }
    return action == .scrollUp ? "已向上滚动" : "已向下滚动"
  }

  private func find(
    _ element: AXUIElement, depth: Int = 0, where match: (AXUIElement) -> Bool
  ) -> AXUIElement? {
    if match(element) { return element }
    guard depth < 14, let children = attribute(element, kAXChildrenAttribute) as? [AXUIElement]
    else { return nil }
    for child in children {
      if let hit = find(child, depth: depth + 1, where: match) { return hit }
    }
    return nil
  }

  private func role(_ element: AXUIElement) -> String? {
    attribute(element, kAXRoleAttribute) as? String
  }

  private func postMouse(_ action: WindowControlAction, at point: CGPoint, to pid: pid_t) -> Bool {
    guard let source = CGEventSource(stateID: .privateState),
      let down = CGEvent(
        mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: point,
        mouseButton: .left),
      let up = CGEvent(
        mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: point,
        mouseButton: .left)
    else { return false }
    down.postToPid(pid)
    up.postToPid(pid)
    return true
  }

  private func postDrag(from start: CGPoint, to end: CGPoint, pid: pid_t) -> Bool {
    guard let source = CGEventSource(stateID: .privateState),
      let down = CGEvent(
        mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: start,
        mouseButton: .left)
    else { return false }
    down.postToPid(pid)
    for step in 1...8 {
      let progress = CGFloat(step) / 8
      let point = CGPoint(
        x: start.x + (end.x - start.x) * progress, y: start.y + (end.y - start.y) * progress)
      guard let drag = CGEvent(
        mouseEventSource: source, mouseType: .leftMouseDragged, mouseCursorPosition: point,
        mouseButton: .left) else { return false }
      drag.postToPid(pid)
    }
    guard let up = CGEvent(
      mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: end,
      mouseButton: .left) else { return false }
    up.postToPid(pid)
    return true
  }

  private func postScroll(
    _ action: WindowControlAction, at point: CGPoint, pid: pid_t
  ) -> Bool {
    guard let source = CGEventSource(stateID: .privateState),
      let event = CGEvent(
        scrollWheelEvent2Source: source, units: .line, wheelCount: 1,
        wheel1: action == .scrollUp ? 2 : -2, wheel2: 0, wheel3: 0) else { return false }
    event.location = point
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
