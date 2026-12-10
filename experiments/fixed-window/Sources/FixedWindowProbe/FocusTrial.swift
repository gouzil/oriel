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

    func stop(_ why: String) {
        guard requested, stopped == nil else { return }
        stopped = why
        reason = "只读 · " + why
        grant = nil
    }

    func check(_ target: SafariTarget, visibleAndFresh: Bool) {
        guard requested, stopped == nil else { return }
        guard AXIsProcessTrusted() else { return stop("缺少辅助功能权限") }
        guard visibleAndFresh else {
            // A still page can go idle. Invalidate every outstanding gesture.
            grant = nil
            reason = "只读 · 等待同一可见窗口的新帧"
            return
        }
        guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.Notes" else {
            if notesEditor != nil { stop("源机焦点离开备忘录") }
            else { reason = "只读 · 等待源机在备忘录正文输入" }
            return
        }
        let system = AXUIElementCreateSystemWide()
        guard let editor = axElement(system, kAXFocusedUIElementAttribute),
              attribute(editor, kAXRoleAttribute) as? String == kAXTextAreaRole,
              let notesPID = NSWorkspace.shared.frontmostApplication?.processIdentifier else {
            if notesEditor != nil { stop("备忘录编辑焦点变化") }
            else { reason = "只读 · 等待备忘录正文焦点" }
            return
        }
        var owner: pid_t = 0
        guard AXUIElementGetPid(editor, &owner) == .success, owner == notesPID else {
            return stop("无法核对源机键盘焦点")
        }
        guard target.observesDestruction, let a = target.witness,
              let windows = attribute(target.application, kAXWindowsAttribute) as? [AXUIElement],
              windows.count == 2, windows.contains(where: { CFEqual($0, a) }),
              attribute(a, kAXTitleAttribute) as? String == titleA,
              let b = windows.first(where: { attribute($0, kAXTitleAttribute) as? String == titleB }),
              let key = axElement(target.application, kAXFocusedWindowAttribute), CFEqual(key, a),
              let frame = bounds(a), frame.size == target.original.frame.size else {
            return stop("无法确认 Safari 键盘目标为原 A 窗口")
        }
        guard let point = CGEvent(source: nil)?.location else { return stop("无法核对源指针") }
        if let notesEditor, !CFEqual(notesEditor, editor) { return stop("备忘录编辑焦点变化") }
        if let otherWindow, !CFEqual(otherWindow, b) { return stop("Safari B 已更换") }
        if let pointer, pointer != point { return stop("源指针发生移动") }
        notesEditor = editor
        otherWindow = b
        pointer = point
        if grant == nil { grant = UUID() }
        reason = "试投 · 仅限本轮 Safari A/B 测量"
    }

    var hasArmed: Bool { notesEditor != nil }

    func send(_ attempt: Attempt, to target: SafariTarget) -> Bool {
        guard grant != nil else { return false }
        guard let a = target.witness, let frame = bounds(a),
              let source = CGEventSource(stateID: .privateState) else {
            stop("无法确认目标窗口或建立输入事件")
            return false
        }
        let events: [CGEvent?]
        switch attempt.gesture {
        case .stop: return false
        case .click, .scrollUp, .scrollDown:
            // Keep all pointer probes in page content, away from browser chrome.
            guard (0.08...0.92).contains(attempt.x), (0.30...0.90).contains(attempt.y) else { return false }
            let point = CGPoint(x: frame.minX + attempt.x * frame.width, y: frame.minY + attempt.y * frame.height)
            if attempt.gesture == .click {
                events = [CGEvent(mouseEventSource: source, mouseType: .leftMouseDown,
                                  mouseCursorPosition: point, mouseButton: .left),
                          CGEvent(mouseEventSource: source, mouseType: .leftMouseUp,
                                  mouseCursorPosition: point, mouseButton: .left)]
            } else {
                let event = CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 1,
                                    wheel1: attempt.gesture == .scrollUp ? 2 : -2, wheel2: 0, wheel3: 0)
                event?.location = point
                events = [event]
            }
        default:
            let codes: [Gesture: CGKeyCode] = [.find: 3, .o: 31, .r: 15, .i: 34, .e: 14, .l: 37, .escape: 53]
            guard let key = codes[attempt.gesture] else { return false }
            let pair = [true, false].map { CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: $0) }
            for event in pair { event?.flags = attempt.gesture == .find ? .maskCommand : [] }
            events = pair
        }
        guard events.allSatisfy({ $0 != nil }) else {
            stop("未能建立完整的输入事件")
            return false
        }
        guard AXIsProcessTrusted() else { stop("缺少辅助功能权限"); return false }
        for event in events.compactMap({ $0 }) { event.postToPid(target.identity.pid) }
        return true
    }
}
