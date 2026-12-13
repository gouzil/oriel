import AppKit
import ScreenCaptureKit

// Known AppKit lifecycle events provide a local control for the same stream,
// frame gate and native viewer used by the Safari experiment.
private final class PanelTarget: CaptureTarget {
    let label = "AppKit 对照 A"
    let original: SCWindow
    let identity: Target
    let panel: NSPanel
    var size: CGSize { panel.frame.size }
    var closed = false

    init(_ panel: NSPanel, window: SCWindow, start: Date) {
        self.panel = panel
        original = window
        identity = Target(device: localDevice(), pid: getpid(), launched: start,
                          window: window.windowID, generation: UUID())
    }
    func visibility() -> Visibility {
        if closed { return .closed }
        if NSApp.isHidden { return .hidden }
        if panel.isMiniaturized { return .minimized }
        return .visible
    }
}

@available(macOS 14.4, *)
@MainActor func runPanelControl(_ exchange: Exchange, record: Bool) async throws {
    func panel(_ name: String) -> NSPanel {
        let origin = NSScreen.main?.visibleFrame.origin ?? .zero
        let box = CGRect(x: origin.x + 18, y: origin.y + 18, width: 270, height: 85)
        let p = NSPanel(contentRect: box, styleMask: [.titled, .miniaturizable, .closable, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        p.title = name
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.contentView = NSTextField(labelWithString: name)
        p.orderFront(nil)
        return p
    }
    func phase(_ name: String, _ action: () -> Void) async throws {
        try exchange.write(Marker(id: UUID(), name: "transition-" + name), to: "case.json")
        try await Task.sleep(nanoseconds: 300_000_000)
        action()
        try await Task.sleep(nanoseconds: 800_000_000)
        try exchange.write(Marker(id: UUID(), name: name), to: "case.json")
        try await Task.sleep(nanoseconds: 1_600_000_000)
    }
    NSApp.setActivationPolicy(.accessory)
    let a = panel("Oriel control A")
    let number = CGWindowID(a.windowNumber)
    let content = try await SCShareableContent.currentProcess
    guard let own = content.windows.first(where: { $0.windowID == number && $0.owningApplication?.processID == getpid() }),
          let start = processStart(getpid()) else { throw ProbeError("无法识别本进程的测试面板。") }
    let target = PanelTarget(a, window: own, start: start)
    let trace = try Trace(exchange.file("source.jsonl"))
    let sender = Source(target: target, exchange: exchange, trace: trace, trial: false, exitOnEnd: !record)
    defer { withExtendedLifetime(sender) {} }
    let finishMovie = try await sender.start(recordPanelTo: record ? exchange.file("source-panel.mp4") : nil)
    try exchange.write(true, to: "panel-ready.json")
    let ready = exchange.file(record ? "receiver-movie-ready.json" : "receiver.jsonl")
    for _ in 0..<300 {
        if FileManager.default.fileExists(atPath: ready.path) { break }
        try await Task.sleep(nanoseconds: 100_000_000)
    }
    guard FileManager.default.fileExists(atPath: ready.path) else {
        throw ProbeError("30 秒内未连接测试接收窗。")
    }
    var animate = true
    var counter = 0
    let timer = Timer(timeInterval: 0.1, repeats: true) { _ in
        if animate {
            counter += 1
            (a.contentView as? NSTextField)?.stringValue = "Oriel A · \(counter)"
        }
    }
    RunLoop.main.add(timer, forMode: .common)
    defer { timer.invalidate() }
    var b: NSPanel?
    try await phase("open") {}
    try await phase("cover") { b = panel("Oriel control B") }
    try await phase("static") { animate = false }
    try await phase("minimize") { animate = true; a.miniaturize(nil) }
    try await phase("restore") { a.deminiaturize(nil) }
    try await phase("hide") { NSApp.hide(nil) }
    try await phase("show") { NSApp.unhideWithoutActivation() }
    if let finishMovie {
        try await finishMovie()
        trace.record("movieFinished")
    }
    try exchange.write(Marker(id: UUID(), name: "close-reopen"), to: "case.json")
    a.close()
    target.closed = true
    let replacement = panel("Oriel control A")
    trace.record("sameTitleReplacement", ["original": number, "replacement": replacement.windowNumber])
    b?.close()
    if record {
        // Keep both processes alive through the receiver's terminal draw and file finalization.
        for _ in 0..<120 {
            if let generation = try? exchange.read("receiver-movie-finished.json", UUID.self),
               generation == target.identity.generation { exit(0) }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw ProbeError("接收端录像缺少结束确认。")
    }
    // The normal Source writes the terminal snapshot and exits on its next tick.
    try await Task.sleep(nanoseconds: 1_000_000_000)
    throw ProbeError("原会话未在关闭后结束。")
}
