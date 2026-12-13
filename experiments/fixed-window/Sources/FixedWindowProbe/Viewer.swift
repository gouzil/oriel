import AppKit
import ScreenCaptureKit

final class FrameView: NSView {
    var picture: NSImage? { didSet { needsDisplay = true } }
    var gesture: ((Gesture, CGPoint, Bool) -> Void)?
    var drawn: (() -> Void)?
    var markRound: (() -> Void)?
    override var acceptsFirstResponder: Bool { true }

    private var imageRect: CGRect {
        guard let size = picture?.size, size.width > 0, size.height > 0 else { return .zero }
        let scale = min(bounds.width / size.width, bounds.height / size.height)
        let w = size.width * scale, h = size.height * scale
        return CGRect(x: bounds.midX - w / 2, y: bounds.midY - h / 2, width: w, height: h)
    }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
        guard let picture else { return }
        picture.draw(in: imageRect)
        if window?.occlusionState.contains(.visible) == true { drawn?() }
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command && event.charactersIgnoringModifiers?.lowercased() == "f" {
            gesture?(.find, .zero, false)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 111 { gesture?(.stop, .zero, false); return } // F12
        if event.keyCode == 100 { gesture?(.find, .zero, true); return } // F8, always unauthorized
        if event.keyCode == 101 { markRound?(); return } // F9
        if event.keyCode == 53 { gesture?(.escape, .zero, false); return }
        // A remote keyboard that drops its command flag turns ⌘F into a bare f.
        // The worksheet has no other use for that key, so treat it as find too.
        if event.keyCode == 3, event.modifierFlags.intersection([.option, .control]).isEmpty {
            gesture?(.find, .zero, false)
            return
        }
        guard event.modifierFlags.intersection([.command, .option, .control]).isEmpty,
              let text = event.characters, text.count == 1, let key = Gesture(rawValue: text) else { return }
        gesture?(key, .zero, false)
    }
    private func pointer(_ event: NSEvent, _ action: Gesture) {
        let rect = imageRect
        let p = convert(event.locationInWindow, from: nil)
        guard rect.contains(p) else { return }
        gesture?(action, CGPoint(x: (p.x - rect.minX) / rect.width, y: (rect.maxY - p.y) / rect.height), false)
    }
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        pointer(event, .click)
    }
    override func scrollWheel(with event: NSEvent) {
        if event.scrollingDeltaY != 0 { pointer(event, event.scrollingDeltaY > 0 ? .scrollUp : .scrollDown) }
    }
}

final class Viewer: NSObject, NSWindowDelegate {
    private let exchange: Exchange
    private let identity: Target
    private let trace: Trace
    private let reader = DispatchQueue(label: "fixed-window.read")
    private let writer = DispatchQueue(label: "fixed-window.attempts")
    private var reading = false
    private var awaitingHeartbeat = true
    private var lastHeartbeat = -Double.infinity
    private var state: Snapshot?
    private var imageSequence: Int?
    private var drawnSequence: Int?
    private var focus: UUID?
    private var nextSequence = 1
    private var round = 0
    private var marker: Marker?
    private var recordingPanel = false
    private var closing = false
    private let imageView = FrameView()
    private let status = NSTextField(labelWithString: "正在等待源窗口")
    private let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 740, height: 510),
                                  styleMask: [.titled, .closable, .resizable, .miniaturizable],
                                  backing: .buffered, defer: false)

    init(exchange: Exchange) throws {
        self.exchange = exchange
        identity = try exchange.read("target.json", Target.self)
        trace = try Trace(exchange.file("receiver.jsonl"))
        super.init()
        trace.record("receiver", environment().merging([
            "device": localDevice().uuidString, "generation": identity.generation.uuidString
        ]) { a, _ in a })
    }

    func show() {
        window.title = "Fixed 窗口实验"
        window.delegate = self
        let content = window.contentView!
        for view in [status, imageView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            status.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            status.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            status.topAnchor.constraint(equalTo: content.topAnchor, constant: 8),
            imageView.topAnchor.constraint(equalTo: status.bottomAnchor, constant: 8),
            imageView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            imageView.bottomAnchor.constraint(equalTo: content.bottomAnchor)
        ])
        imageView.gesture = { [weak self] in self?.attempt($0, point: $1, challenge: $2) }
        imageView.markRound = { [weak self] in
            guard let self, self.window.isKeyWindow, NSApp.isActive else { return }
            self.round += 1
            let next = Marker(id: UUID(), name: String(format: "round-%02d", self.round))
            self.writer.async {
                do { try self.exchange.write(next, to: "case.json") }
                catch { fail("无法标记实验轮次：\(error.localizedDescription)") }
            }
        }
        imageView.drawn = { [weak self] in
            guard let self, let seq = self.imageSequence, seq != self.drawnSequence else { return }
            self.drawnSequence = seq
            self.log("drawn", ["seq": seq, "key": self.window.isKeyWindow])
        }
        window.center()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(imageView)
        NSApp.activate(ignoringOtherApps: true)
        let timer = Timer(timeInterval: 0.08, repeats: true) { [weak self] _ in self?.poll() }
        RunLoop.main.add(timer, forMode: .common)
        let injectTimer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in self?.pollInject() }
        RunLoop.main.add(injectTimer, forMode: .common)
    }

    private func log(_ name: String, _ fields: [String: Any]) {
        // Preserve observation time even when a share takes time to flush.
        var row = fields
        row["observedUptime"] = ProcessInfo.processInfo.systemUptime
        row["observedWall"] = Date().timeIntervalSince1970
        let event = row
        writer.async { self.trace.record(name, event) }
    }

    @available(macOS 15, *)
    @MainActor func recordPanel() async throws {
        let current = try exchange.read("state.json", Snapshot.self)
        guard current.sourceLabel == "AppKit 对照 A", current.target == identity else {
            throw ProbeError("面板录像仅用于 AppKit 对照。")
        }
        recordingPanel = true
        let content = try await SCShareableContent.currentProcess
        guard let own = content.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) }) else {
            throw ProbeError("无法识别本进程的接收窗口。")
        }
        let finish = try await recordPanelWindow(own, to: exchange.file("receiver-window.mp4"))
        log("movieStarted", [:])
        try exchange.write(true, to: "receiver-movie-ready.json")
        while !closing && state?.visibility.ended != true {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        // Include the terminal reason and blank view in the recording.
        if !closing { try await Task.sleep(nanoseconds: 900_000_000) }
        try await finish()
        log("movieFinished", [:])
        setFocus(nil)
        writer.sync {}
        try exchange.write(identity.generation, to: "receiver-movie-finished.json")
        NSApp.terminate(nil)
    }
    private func clear(_ reason: String) {
        state = nil
        awaitingHeartbeat = true
        imageSequence = nil
        imageView.picture = nil
        if status.stringValue != reason { log("receiverStatus", ["reason": reason]) }
        status.stringValue = reason
    }
    private var injectOffset: UInt64 = 0
    private func pollInject() {
        let url = exchange.file("inject.jsonl")
        guard let handle = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? handle.close() }
        let end = (try? handle.seekToEnd()) ?? 0
        if end < injectOffset { injectOffset = 0 }
        guard end > injectOffset else { return }
        try? handle.seek(toOffset: injectOffset)
        let data = (try? handle.readToEnd()) ?? Data()
        injectOffset = end
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let name = object["gesture"] as? String,
                  let gesture = Gesture(rawValue: name) else { continue }
            let x = object["x"] as? Double ?? 0
            let y = object["y"] as? Double ?? 0
            attempt(gesture, point: CGPoint(x: x, y: y), challenge: false, injected: true)
        }
    }

    private func poll() {
        if let state, !state.visibility.ended, ProcessInfo.processInfo.systemUptime - lastHeartbeat > 2 {
            clear("连接中断 · 等待同一会话")
        }
        guard !reading else { return }
        reading = true
        reader.async {
            let value = try? self.exchange.read("state.json", Snapshot.self)
            DispatchQueue.main.async {
                self.reading = false
                if let value { self.apply(value) }
            }
        }
    }
    private var highestRevision = 0
    private func apply(_ snapshot: Snapshot) {
        guard snapshot.target == identity else { clear("窗口实例已更换 · 请重新选择"); return }
        guard snapshot.revision > highestRevision else { return }
        highestRevision = snapshot.revision
        // A file may survive a crashed source. Observe live advancement before
        // presenting its pixels, both at launch and after losing the heartbeat.
        if awaitingHeartbeat && !snapshot.visibility.ended {
            awaitingHeartbeat = false
            return
        }
        lastHeartbeat = ProcessInfo.processInfo.systemUptime
        state = snapshot
        if let next = snapshot.marker, next != marker {
            marker = next
            log("mark", ["case": next.name, "id": next.id.uuidString])
        }
        window.title = snapshot.sourceLabel + " · " + (marker?.name ?? "Fixed 窗口实验")
        if imageSequence != snapshot.shownSequence {
            imageSequence = snapshot.shownSequence
            imageView.picture = snapshot.image.flatMap(NSImage.init(data:))
        }
        if status.stringValue != snapshot.reason {
            log("receiverStatus", ["reason": snapshot.reason, "rawSeq": snapshot.rawSequence])
        }
        status.stringValue = snapshot.reason
    }

    func windowDidBecomeKey(_ notification: Notification) { setFocus(UUID()) }
    func windowDidResignKey(_ notification: Notification) { setFocus(nil) }
    private func setFocus(_ id: UUID?) {
        focus = id
        writer.async {
            do { try self.exchange.write(ReceiverFocus(id: id), to: "focus.json") }
            catch { fail("无法记录接收窗口焦点：\(error.localizedDescription)") }
            self.trace.record("receiverFocus", ["key": id != nil])
        }
    }
    func windowWillClose(_ notification: Notification) {
        setFocus(nil)
        closing = true
        if recordingPanel { return }
        writer.sync {}
        NSApp.terminate(nil)
    }

    private func attempt(_ gesture: Gesture, point: CGPoint, challenge: Bool, injected: Bool = false) {
        guard let focus, let state else { return }
        if !injected, !(NSApp.isActive && window.isKeyWindow) { return }
        if state.grant == nil && !challenge && gesture != .stop {
            log("suppressed", ["gesture": gesture.rawValue, "reason": state.reason])
            return
        }
        let n = nextSequence
        nextSequence += 1
        let attempt = Attempt(target: identity, sequence: n, focus: focus,
                              grant: challenge ? nil : state.grant, observedUptime: state.sourceUptime,
                              gesture: gesture, x: point.x, y: point.y)
        writer.async {
            if gesture == .stop {
                do { try self.exchange.write(true, to: "fault.json") }
                catch { fail("无法停止试投：\(error.localizedDescription)") }
            }
            do { try self.exchange.write(attempt, to: "attempt-\(n).json") }
            catch { fail("无法写入测试事件：\(error.localizedDescription)") }
            self.trace.record(challenge ? "denialChallenge" : "attempt",
                              ["attempt": n, "gesture": gesture.rawValue, "injected": injected])
        }
    }
}
