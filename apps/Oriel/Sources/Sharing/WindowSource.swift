import AppKit
import ApplicationServices
import Darwin
import ScreenCaptureKit

struct AXWindowCandidate: Equatable {
  let pid: pid_t
  let windowID: CGWindowID?
}

enum AXWindowMatcher {
  static func resolve<Window>(
    pid: pid_t, windowID: CGWindowID,
    read: (_ fresh: Bool) throws -> [(Window, AXWindowCandidate)]
  ) throws -> Window {
    func bind(fresh: Bool) throws -> Window {
      let windows = try read(fresh)
      let index = try match(pid: pid, windowID: windowID, candidates: windows.map(\.1))
      return windows[index].0
    }
    do { return try bind(fresh: false) }
    catch AXTargetError.invalidElement { return try bind(fresh: true) }
  }

  /// Only the window server number can establish the witness within a PID.
  static func match(
    pid: pid_t, windowID: CGWindowID,
    candidates: [AXWindowCandidate]
  ) throws -> Int {
    guard !candidates.isEmpty else { throw AXTargetError.empty }
    let scoped = candidates.indices.filter { candidates[$0].pid == pid }
    let exact = scoped.filter { candidates[$0].windowID == windowID }
    guard exact.count <= 1 else { throw AXTargetError.ambiguous }
    if let index = exact.first { return index }
    let unidentified = scoped.filter { candidates[$0].windowID == nil }.count
    if unidentified > 1 { throw AXTargetError.ambiguous }
    if unidentified == 1 { throw AXTargetError.missingNumber }
    throw SharingError.windowMismatch
  }
}

enum AXTargetError: LocalizedError {
  case unreadable, empty, ambiguous, missingNumber, invalidElement

  var errorDescription: String? {
    switch self {
    case .unreadable: "无法读取源应用的辅助功能窗口列表"
    case .empty: "源应用未提供辅助功能窗口"
    case .ambiguous: "源应用有多个辅助功能窗口，无法确认控制目标"
    case .missingNumber: "辅助功能元素缺少可核对的窗口编号"
    case .invalidElement: "源窗口的辅助功能元素已失效，请重试"
    }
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
  enum Match<Node> {
    case area(Node), absent, ambiguous, unreadable
  }

  static let nodeLimit = 256

  static func locate<Node>(
    in window: Node, at point: CGPoint, bounds: (Node) -> CGRect?,
    isArea: (Node) -> Bool?, children: (Node) -> [Node]?
  ) -> Match<Node> {
    var pending = [window]
    var match: Node?
    for _ in 0..<nodeLimit {
      guard let node = pending.popLast() else { return match.map(Match.area) ?? .absent }
      let frame = bounds(node)
      if let frame, !frame.contains(point) { continue }
      guard let area = isArea(node) else { return .unreadable }
      if area {
        guard frame != nil else { return .unreadable }
        guard match == nil else { return .ambiguous }
        match = node
      }
      guard let items = children(node), items.count <= nodeLimit - pending.count else {
        return .unreadable
      }
      pending.append(contentsOf: items)
    }
    return pending.isEmpty ? (match.map(Match.area) ?? .absent) : .unreadable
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
  let windowID: CGWindowID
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
    controls = controls.filter { known[$0.key] != nil }
    return rows
  }

  func windows() async throws -> [WindowEntry] { try await inventory().map(\.0) }

  func capture(_ id: String) async throws -> SCWindow {
    // A granted window already has an SCWindow from enumeration. Reuse it
    // only while the live owner, visibility and full frame still match.
    if let window = known[id], isLiveCapture(window, id: id) { return window }
    guard let window = try await inventory().first(where: { $0.0.id == id })?.1,
      isLiveCapture(window, id: id) else {
      throw SharingError.unavailable
    }
    return window
  }

  private func isLiveCapture(_ window: SCWindow, id: String) -> Bool {
    guard permissions.recording, let identity = parseWindowIdentity(id),
      let owner = window.owningApplication, owner.processID == identity.pid,
      window.windowID == identity.windowID,
      let app = NSRunningApplication(processIdentifier: identity.pid), !app.isTerminated,
      app.launchDate?.timeIntervalSince1970.bitPattern == identity.launched,
      app.activationPolicy == .regular,
      WindowPrivacy.allows(
        application: owner.applicationName, bundleID: owner.bundleIdentifier, hidden: app.isHidden),
      let row = windowRow(identity.windowID),
      row[kCGWindowOwnerPID as String] as? pid_t == identity.pid,
      row[kCGWindowLayer as String] as? Int == 0,
      row[kCGWindowIsOnscreen as String] as? Bool == true
    else { return false }
    return frame(in: row) == window.frame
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
    _ = try currentTarget(id)
  }

  func controlAvailability(_ id: String) async -> WindowControlAvailability {
    guard permissions.accessibility else { return .unavailable("缺少辅助功能权限") }
    do {
      return validate(try currentTarget(id))
    } catch {
      return .unavailable(error.localizedDescription)
    }
  }

  func windowAvailability(_ id: String) async -> WindowControlAvailability {
    guard let identity = parseWindowIdentity(id) else {
      return .unavailable("无法确认原窗口")
    }
    guard let app = NSRunningApplication(processIdentifier: identity.pid), !app.isTerminated,
      app.launchDate?.timeIntervalSince1970.bitPattern == identity.launched
    else { return .paused("源应用已退出或实例已更换") }
    if app.isHidden { return .paused("源窗口已隐藏") }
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

  private func currentTarget(_ id: String) throws -> ControlTarget {
    guard permissions.accessibility else { throw SharingError.unavailable }
    guard let identity = parseWindowIdentity(id),
      let app = NSRunningApplication(processIdentifier: identity.pid), !app.isTerminated,
      let launched = app.launchDate, launched.timeIntervalSince1970.bitPattern == identity.launched,
      let row = windowRow(identity.windowID),
      row[kCGWindowOwnerPID as String] as? pid_t == identity.pid
    else {
      controls.removeValue(forKey: id)
      throw SharingError.unavailable
    }

    let previous = controls.removeValue(forKey: id)
    var application = previous?.axApplication ?? axApplication(pid: identity.pid)
    let witness = try AXWindowMatcher.resolve(pid: identity.pid, windowID: identity.windowID) { fresh in
      if fresh { application = axApplication(pid: identity.pid) }
      let windows = try axWindows(application)
      var invalidElement = previous.map { cached in
        !windows.contains { CFEqual($0, cached.witness) }
      } ?? false
      var candidates: [(AXUIElement, AXWindowCandidate)] = []
      for element in windows where !candidates.contains(where: { CFEqual($0.0, element) }) {
        var pid: pid_t = 0
        let status = AXUIElementGetPid(element, &pid)
        if status == .invalidUIElement { invalidElement = true }
        guard status == .success else { continue }
        do {
          let number = pid == identity.pid ? try axWindowID(element) : nil
          candidates.append((element, AXWindowCandidate(pid: pid, windowID: number)))
        } catch AXTargetError.invalidElement {
          invalidElement = true
        }
      }
      if invalidElement && !candidates.contains(where: { $0.1.windowID == identity.windowID }) {
        throw AXTargetError.invalidElement
      }
      guard !candidates.isEmpty else { throw AXTargetError.unreadable }
      return candidates
    }
    let target = ControlTarget(
      windowID: identity.windowID, application: app, pid: identity.pid, launched: launched,
      axApplication: application, witness: witness)
    controls[id] = target
    return target
  }

  private func axApplication(pid: pid_t) -> AXUIElement {
    let application = AXUIElementCreateApplication(pid)
    _ = AXUIElementSetMessagingTimeout(application, 1.5)
    return application
  }

  private func axWindows(_ application: AXUIElement) throws -> [AXUIElement] {
    var value: CFTypeRef?
    let status = AXUIElementCopyAttributeValue(application, kAXWindowsAttribute as CFString, &value)
    if status == .invalidUIElement { throw AXTargetError.invalidElement }
    guard status == .success, let windows = value as? [AXUIElement] else {
      throw AXTargetError.unreadable
    }
    guard !windows.isEmpty else { throw AXTargetError.empty }
    return windows
  }

  private func validate(_ target: ControlTarget) -> WindowControlAvailability {
    if target.application.isTerminated || (kill(target.pid, 0) == -1 && errno == ESRCH) {
      return .paused("源应用已退出")
    }
    guard NSRunningApplication(processIdentifier: target.pid)?.launchDate == target.launched else {
      return .paused("源应用实例已更换")
    }
    let hidden =
      target.application.isHidden
      || (attribute(target.axApplication, kAXHiddenAttribute) as? Bool) == true
    if hidden { return .paused("源窗口已隐藏") }
    if (attribute(target.witness, kAXMinimizedAttribute) as? Bool) == true {
      return .paused("源窗口已最小化")
    }
    guard let row = windowRow(target.windowID) else {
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

  private func owns(
    _ element: AXUIElement, target: ControlTarget, allowMissingWindowAttribute: Bool = false
  ) -> Bool {
    var pid: pid_t = 0
    guard AXUIElementGetPid(element, &pid) == .success, pid == target.pid else { return false }
    var owner: CFTypeRef?
    let status = AXUIElementCopyAttributeValue(element, kAXWindowAttribute as CFString, &owner)
    if status == .success {
      guard let owner, CFEqual(owner, target.witness) else { return false }
    } else {
      guard allowMissingWindowAttribute, status == .noValue || status == .attributeUnsupported
      else { return false }
    }
    return belongs(element, to: target.witness)
  }

  private func click(_ event: WindowControlEvent, _ target: ControlTarget) -> WindowControlResult {
    guard let frame = gestureFrame(event, target) else {
      return result(event, .paused, "无法确认点击窗口或尺寸")
    }
    guard let point = point(event.x, event.y, in: frame) else {
      return result(event, .failed, "点击坐标无效")
    }
    let window = target.windowID
    if let element = element(at: point, in: target), owns(element, target: target),
      AXPressPolicy.isPressable(role(element)),
      actionNames(element)?.contains(kAXPressAction) == true,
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
      postDrag(from: start, to: end, window: target.windowID, frame: frame, pid: target.pid,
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
    // A fully read tree found no AX area. Only a focused, topmost target may
    // receive a window-numbered wheel event.
    guard focused(target), topWindow(at: point, matches: target) else {
      return result(event, .paused, "后台窗口的滚动位置没有可定向操作的滚动区域")
    }
    guard CGPreflightPostEventAccess() else {
      return result(event, .unavailable, "源机缺少事件投递权限")
    }
    guard postScroll(
        event.action, at: point, window: target.windowID, frame: frame, pid: target.pid,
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
    let id = target.windowID
    guard (try? axWindowID(target.witness)) == id else { return nil }
    return CaptureGeometry.verifiedFrame(
      ax: bounds(target.witness), live: liveFrame(id), picture: event.pictureSize)
  }

  private func validGesture(_ event: WindowControlEvent, _ target: ControlTarget, frame: CGRect) -> Bool {
    guard permissions.accessibility, case .available = validate(target),
      let windows = try? axWindows(target.axApplication),
      windows.contains(where: { CFEqual($0, target.witness) }),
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
    windowRow(id).flatMap(frame(in:))
  }

  private func frame(in row: [String: Any]) -> CGRect? {
    guard let dictionary = row[kCGWindowBounds as String] as? NSDictionary else { return nil }
    return CGRect(dictionaryRepresentation: dictionary)
  }

  private func axWindowID(_ element: AXUIElement) throws -> CGWindowID? {
    guard let function = axWindowIDFunction else { return nil }
    var windowID: CGWindowID = 0
    let status = function(element, &windowID)
    if status == .invalidUIElement { throw AXTargetError.invalidElement }
    return status == .success && windowID != 0 ? windowID : nil
  }

  private func parseWindowIdentity(_ id: String) -> (pid: pid_t, launched: UInt64, windowID: CGWindowID)? {
    let parts = id.split(separator: "/")
    guard parts.count == 4, let bootSession, parts[0] == bootSession,
      let pid = Int32(parts[1]), let launched = UInt64(parts[2]),
      let windowID = UInt32(parts[3])
    else { return nil }
    return (pid, launched, windowID)
  }

  private func topWindow(at point: CGPoint, matches target: ControlTarget) -> Bool {
    let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
    guard let rows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
      return false
    }
    return WindowOcclusion.isTop(
      at: point, window: target.windowID, pid: target.pid, ownPID: getpid(), rows: rows)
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

  private func actionNames(_ element: AXUIElement) -> [String]? {
    var names: CFArray?
    let status = AXUIElementCopyActionNames(element, &names)
    if status == .actionUnsupported { return [] }
    return status == .success ? names as? [String] : nil
  }

  private func scrollChildren(_ element: AXUIElement) -> [AXUIElement]? {
    let attribute = kAXChildrenAttribute as CFString
    var value: CFTypeRef?
    switch AXUIElementCopyAttributeValue(element, attribute, &value) {
    case .success: return value as? [AXUIElement]
    case .attributeUnsupported, .noValue: return []
    case .cannotComplete:
      // Some providers can return indexed children after a bulk read fails.
      var count = 0
      guard AXUIElementGetAttributeValueCount(element, attribute, &count) == .success,
        (0...ScrollTarget.nodeLimit).contains(count) else { return nil }
      if count == 0 { return [] }
      var children: CFArray?
      guard AXUIElementCopyAttributeValues(element, attribute, 0, count + 1, &children) == .success,
        let items = children as? [AXUIElement], items.count == count else { return nil }
      return items
    default: return nil
    }
  }

  private func scroll(
    _ event: WindowControlEvent, _ target: ControlTarget, at point: CGPoint, verify: () -> Bool
  ) -> WindowControlResult? {
    let action = event.action
    // Some scroll objects omit AXWindow. Their parent chain must still reach
    // the exact granted AX window, and any reported AXWindow must agree.
    func ownsScrollElement(_ element: AXUIElement) -> Bool {
      owns(element, target: target, allowMissingWindowAttribute: true)
    }
    let area: AXUIElement
    if let hit = element(at: point, in: target), ownsScrollElement(hit),
      let enclosing = scrollArea(containing: hit, in: target.witness),
      ownsScrollElement(enclosing), bounds(enclosing)?.contains(point) == true {
      area = enclosing
    } else {
      switch ScrollTarget.locate(
        in: target.witness, at: point, bounds: bounds,
        isArea: { role($0).map { $0 == kAXScrollAreaRole } }, children: scrollChildren)
      {
      case .area(let match): area = match
      case .absent: return nil
      case .ambiguous: return result(event, .paused, "滚动位置有多个辅助功能滚动区域")
      case .unreadable: return result(event, .paused, "无法完整读取目标窗口的滚动区域")
      }
    }
    func validArea() -> Bool {
      role(area) == kAXScrollAreaRole && ownsScrollElement(area)
        && bounds(area)?.contains(point) == true && verify()
    }
    let unverified = result(event, .paused, "无法确认滚动区域或滚动条归属")
    let name = action == .scrollUp ? "AXScrollUpByPage" : "AXScrollDownByPage"
    let actions = actionNames(area)
    let status: AXError
    if actions?.contains(name) == true {
      guard validArea() else { return unverified }
      status = AXUIElementPerformAction(area, name as CFString)
    } else {
      var value: CFTypeRef?
      let barStatus = AXUIElementCopyAttributeValue(
        area, kAXVerticalScrollBarAttribute as CFString, &value)
      if barStatus == .attributeUnsupported || barStatus == .noValue {
        return actions == nil
          ? result(event, .paused, "无法读取滚动区域的辅助功能动作")
          : result(event, .unavailable, "此滚动区域不支持定向上下滚动")
      }
      guard barStatus == .success, let value, CFGetTypeID(value) == AXUIElementGetTypeID() else {
        return result(event, .paused, "无法读取目标滚动区域的垂直滚动条")
      }
      let bar = value as! AXUIElement
      func validBar() -> Bool {
        role(bar) == kAXScrollBarRole && ownsScrollElement(bar) && belongs(bar, to: area)
      }
      guard validBar() else { return unverified }
      let valueName = kAXValueAttribute as CFString
      var writable = DarwinBoolean(false)
      guard AXUIElementIsAttributeSettable(bar, valueName, &writable) == .success,
        let current = attribute(bar, kAXValueAttribute) as? Double, (0...1).contains(current) else {
        return result(event, .paused, "无法读取垂直滚动条的位置或写入状态")
      }
      guard writable.boolValue else {
        return result(event, .unavailable, "此垂直滚动条不支持定向滚动")
      }
      let next = min(1, max(0, current + (action == .scrollUp ? -0.15 : 0.15)))
      guard validBar(), validArea() else { return unverified }
      status = AXUIElementSetAttributeValue(bar, valueName, NSNumber(value: next))
    }
    // A timeout can mean the app already scrolled.
    if status == .actionUnsupported || status == .attributeUnsupported || status == .notImplemented {
      return result(event, .unavailable, "此滚动区域不支持定向上下滚动")
    }
    guard status == .success else {
      return result(event, .failed, "无法确认滚动响应")
    }
    return result(event, .applied, action == .scrollUp ? "已向上滚动" : "已向下滚动")
  }

  private func scrollArea(containing element: AXUIElement, in window: AXUIElement) -> AXUIElement? {
    var current: AXUIElement? = element
    for _ in 0..<64 {
      guard let value = current, !CFEqual(value, window), let role = role(value) else { return nil }
      if role == kAXScrollAreaRole { return value }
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
