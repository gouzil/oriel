import AppKit
import ApplicationServices

// A source-armed experiment in a disposable Safari/Notes session. The candidate
// under test addresses a PID. Only the two-Mac observations can qualify it.
final class FocusTrial {
    let requested: Bool
    private(set) var grant: UUID?
    private(set) var reason = "只读 · 未开启焦点实验"
    private var stopped: String?
    private var notesEditor: AXUIElement?
    private var otherWindow: AXUIElement?
    private var pointer: CGPoint?

    init(requested: Bool) { self.requested = requested }

    // Accessibility can be revoked from System Settings while a session runs, so
    // the gate is a property: the read-only transition stays testable and the
    // trial re-arms by itself once the permission is back.
    var isTrusted: () -> Bool = { AXIsProcessTrusted() }

    func requireAccessibility() -> Bool {
        guard isTrusted() else {
            pause("缺少辅助功能权限")
            return false
        }
        return true
    }

    // An environment condition suspends the trial instead of ending it: another
    // app taking the source focus, the pointer moving, or accessibility being
    // revoked all return the session to read-only, and it re-arms by itself once
    // the source is back in Notes with its original pointer. Every outstanding
    // gesture is voided, and the baselines are dropped so the next check measures
    // them afresh.
    func pause(_ why: String) {
        guard requested, stopped == nil else { return }
        reason = "只读 · " + why
        grant = nil
        notesEditor = nil
        otherWindow = nil
        pointer = nil
    }

    func stop(_ why: String) {
        guard requested, stopped == nil else { return }
        stopped = why
        reason = "只读 · " + why
        grant = nil
    }

    func check(_ target: SafariTarget, visibleAndFresh: Bool) {
        guard requested, stopped == nil else { return }
        guard requireAccessibility() else { return }
        guard visibleAndFresh else {
            // A still page can go idle. Invalidate every outstanding gesture.
            grant = nil
            reason = "只读 · 等待同一可见窗口的新帧"
            return
        }
        guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.Notes" else {
            if notesEditor != nil { pause("源机焦点离开备忘录") }
            else { reason = "只读 · 等待源机在备忘录正文输入" }
            return
        }
        guard let editor = focusedElement(),
              attribute(editor, kAXRoleAttribute) as? String == kAXTextAreaRole,
              let notesPID = NSWorkspace.shared.frontmostApplication?.processIdentifier else {
            if notesEditor != nil { pause("备忘录编辑焦点变化") }
            else { reason = "只读 · 等待备忘录正文焦点" }
            return
        }
        var owner: pid_t = 0
        guard AXUIElementGetPid(editor, &owner) == .success, owner == notesPID else {
            return pause("无法核对源机键盘焦点")
        }
        guard target.observesDestruction, let a = target.witness,
              let windows = attribute(target.application, kAXWindowsAttribute) as? [AXUIElement],
              windows.count == 2, windows.contains(where: { CFEqual($0, a) }),
              attribute(a, kAXTitleAttribute) as? String == titleA,
              let b = windows.first(where: { attribute($0, kAXTitleAttribute) as? String == titleB }),
              let key = axElement(target.application, kAXFocusedWindowAttribute), CFEqual(key, a),
              let frame = bounds(a), frame.size == target.original.frame.size else {
            return pause("无法确认 Safari 键盘目标为原 A 窗口")
        }
        guard let point = CGEvent(source: nil)?.location else { return pause("无法核对源指针") }
        if let notesEditor, !CFEqual(notesEditor, editor) { return pause("备忘录编辑焦点变化") }
        if let otherWindow, !CFEqual(otherWindow, b) { return pause("Safari B 已更换") }
        if let pointer, pointer != point { return pause("源指针发生移动") }
        notesEditor = editor
        otherWindow = b
        pointer = point
        if grant == nil { grant = UUID() }
        reason = "试投 · 仅限本轮 Safari A/B 测量"
    }

    var hasArmed: Bool { notesEditor != nil }

    // Some macOS versions fail the system-wide focused-element query with
    // kAXErrorCannotComplete. The frontmost application reports the same element
    // through its own kAXFocusedUIElementAttribute, so ask it directly.
    private func focusedElement() -> AXUIElement? {
        if let element = axElement(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute) {
            return element
        }
        guard let front = NSWorkspace.shared.frontmostApplication else { return nil }
        return axElement(AXUIElementCreateApplication(front.processIdentifier), kAXFocusedUIElementAttribute)
    }

    // A delivered gesture names the channel that carried it, so the run log can
    // separate element-level accessibility calls from synthesized events.
    struct Delivery {
        let channel: String
        let detail: String
    }

    // The find term the receiver has typed so far. The accessibility channel sets
    // it as a whole value instead of replaying one key press per character.
    private var findText = ""

    func send(_ attempt: Attempt, to target: SafariTarget) -> Delivery? {
        guard grant != nil else { return nil }
        guard let a = target.witness, let frame = bounds(a) else {
            pause("无法确认目标窗口或建立输入事件")
            return nil
        }
        guard requireAccessibility() else { return nil }
        let pid = target.identity.pid
        let app = AXUIElementCreateApplication(pid)
        switch attempt.gesture {
        case .stop:
            return nil
        case .click:
            // Keep all pointer probes in page content, away from browser chrome.
            guard (0.08...0.92).contains(attempt.x), (0.30...0.90).contains(attempt.y) else { return nil }
            let point = CGPoint(x: frame.minX + attempt.x * frame.width, y: frame.minY + attempt.y * frame.height)
            let ax = press(at: point, in: app)
            if let delivery = ax.delivered { return delivery }
            return post(.click, at: point, to: pid, note: ax.note)
        case .scrollUp, .scrollDown:
            guard (0.08...0.92).contains(attempt.x), (0.30...0.90).contains(attempt.y) else { return nil }
            let point = CGPoint(x: frame.minX + attempt.x * frame.width, y: frame.minY + attempt.y * frame.height)
            if let delivery = scroll(attempt.gesture, in: a) { return delivery }
            return post(attempt.gesture, at: point, to: pid, note: "窗口内没有可滚动的 AX 区域")
        case .find:
            findText = ""
            // Menu key equivalents are the one synthesized path that already
            // reaches a background app, and the page counts the keydown itself.
            if let delivery = postKey(.find, to: pid, note: "菜单快捷键") { return delivery }
            return pressMenuItem(in: app, matching: "查找")
        case .o, .r, .i, .e, .l:
            findText.append(attempt.gesture.rawValue)
            if let delivery = type(findText, in: a) { return delivery }
            return postKey(attempt.gesture, to: pid, note: "窗口内没有可写入的 AX 文本框")
        case .escape:
            findText = ""
            if let delivery = pressButton(in: a, titled: "完成") { return delivery }
            return postKey(.escape, to: pid, note: "查找框没有「完成」按钮")
        }
    }

    // MARK: - Accessibility channel

    private func role(_ element: AXUIElement) -> String? {
        attribute(element, kAXRoleAttribute) as? String
    }

    private func title(_ element: AXUIElement) -> String? {
        attribute(element, kAXTitleAttribute) as? String
    }

    private func actionNames(_ element: AXUIElement) -> [String] {
        var names: CFArray?
        guard AXUIElementCopyActionNames(element, &names) == .success else { return [] }
        return (names as? [String]) ?? []
    }

    private func find(_ element: AXUIElement, depth: Int = 0, where match: (AXUIElement) -> Bool) -> AXUIElement? {
        if match(element) { return element }
        guard depth < 14, let children = attribute(element, kAXChildrenAttribute) as? [AXUIElement] else { return nil }
        for child in children { if let hit = find(child, depth: depth + 1, where: match) { return hit } }
        return nil
    }

    private func press(at point: CGPoint, in app: AXUIElement) -> (delivered: Delivery?, note: String) {
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &element) == .success,
              let element else { return (nil, "该位置没有 AX 元素") }
        let name = role(element) ?? "未知"
        guard actionNames(element).contains(kAXPressAction) else {
            return (nil, "命中 \(name)，但没有 AXPress")
        }
        guard AXUIElementPerformAction(element, kAXPressAction as CFString) == .success else {
            return (nil, "\(name) 的 AXPress 执行失败")
        }
        return (Delivery(channel: "ax", detail: "AXPress \(name)"), "")
    }

    private func scroll(_ gesture: Gesture, in window: AXUIElement) -> Delivery? {
        guard let area = find(window, where: { role($0) == kAXScrollAreaRole }) else { return nil }
        let action = gesture == .scrollUp ? "AXScrollUpByPage" : "AXScrollDownByPage"
        if actionNames(area).contains(action),
           AXUIElementPerformAction(area, action as CFString) == .success {
            return Delivery(channel: "ax", detail: action)
        }
        guard let bar = find(area, where: { element in
                  guard role(element) == kAXScrollBarRole else { return false }
                  return (attribute(element, kAXOrientationAttribute) as? String) == "AXVerticalOrientation"
              }),
              let current = attribute(bar, kAXValueAttribute) as? Double else { return nil }
        let next = min(1, max(0, current + (gesture == .scrollUp ? -0.15 : 0.15)))
        guard AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, NSNumber(value: next)) == .success else {
            return nil
        }
        return Delivery(channel: "ax", detail: String(format: "AXScrollBar %.2f→%.2f", current, next))
    }

    private func type(_ text: String, in window: AXUIElement) -> Delivery? {
        // Only the find banner field: the toolbar's address field would navigate.
        guard let field = find(window, where: { element in
            guard role(element) == kAXTextFieldRole else { return false }
            return ((attribute(element, kAXIdentifierAttribute) as? String) ?? "").contains("FindBanner")
        }) else { return nil }
        guard AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, text as CFString) == .success else {
            return nil
        }
        return Delivery(channel: "ax", detail: "AXValue 查找框 = \(text)")
    }

    private func pressMenuItem(in app: AXUIElement, matching keyword: String) -> Delivery? {
        guard let bar = axElement(app, kAXMenuBarAttribute) else { return nil }
        var best: (element: AXUIElement, title: String)?
        func walk(_ element: AXUIElement, _ depth: Int) {
            guard depth < 6 else { return }
            for child in (attribute(element, kAXChildrenAttribute) as? [AXUIElement]) ?? [] {
                let label = title(child) ?? ""
                if role(child) == kAXMenuItemRole, label.contains(keyword),
                   best == nil || label.count < best!.title.count {
                    best = (child, label)
                }
                walk(child, depth + 1)
            }
        }
        walk(bar, 0)
        guard let best, AXUIElementPerformAction(best.element, kAXPressAction as CFString) == .success else {
            return nil
        }
        return Delivery(channel: "ax", detail: "AXPress 菜单「\(best.title)」")
    }

    private func pressButton(in window: AXUIElement, titled label: String) -> Delivery? {
        guard let button = find(window, where: { role($0) == kAXButtonRole && title($0) == label }),
              AXUIElementPerformAction(button, kAXPressAction as CFString) == .success else { return nil }
        return Delivery(channel: "ax", detail: "AXPress 按钮「\(label)」")
    }

    // MARK: - Event channel (kept as the control condition)

    private func post(_ gesture: Gesture, at point: CGPoint, to pid: pid_t, note: String) -> Delivery? {
        guard let source = CGEventSource(stateID: .privateState) else {
            pause("无法建立输入事件")
            return nil
        }
        let events: [CGEvent?]
        if gesture == .click {
            events = [CGEvent(mouseEventSource: source, mouseType: .leftMouseDown,
                              mouseCursorPosition: point, mouseButton: .left),
                      CGEvent(mouseEventSource: source, mouseType: .leftMouseUp,
                              mouseCursorPosition: point, mouseButton: .left)]
        } else {
            let event = CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 1,
                                wheel1: gesture == .scrollUp ? 2 : -2, wheel2: 0, wheel3: 0)
            event?.location = point
            events = [event]
        }
        guard events.allSatisfy({ $0 != nil }) else {
            pause("未能建立完整的输入事件")
            return nil
        }
        for event in events.compactMap({ $0 }) { event.postToPid(pid) }
        return Delivery(channel: "event", detail: "postToPid \(gesture.rawValue) · " + note)
    }

    private func postKey(_ gesture: Gesture, to pid: pid_t, note: String) -> Delivery? {
        guard let source = CGEventSource(stateID: .privateState) else {
            pause("无法建立输入事件")
            return nil
        }
        let codes: [Gesture: CGKeyCode] = [.find: 3, .o: 31, .r: 15, .i: 34, .e: 14, .l: 37, .escape: 53]
        guard let key = codes[gesture] else { return nil }
        let pair = [true, false].map { CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: $0) }
        for event in pair { event?.flags = gesture == .find ? .maskCommand : [] }
        guard pair.allSatisfy({ $0 != nil }) else { pause("未能建立完整的输入事件"); return nil }
        for event in pair.compactMap({ $0 }) { event.postToPid(pid) }
        return Delivery(channel: "event", detail: "postToPid \(gesture.rawValue) · " + note)
    }
}
