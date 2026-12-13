import AppKit
import CoreImage
import ScreenCaptureKit

// Capture callbacks, timers and workspace observers share the main queue.
// ScreenCaptureKit can deliver termination on another queue; hop back in that delegate.
final class Source: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let target: CaptureTarget
    private let exchange: Exchange
    private let trace: Trace
    private let trial: FocusTrial
    private let exitOnEnd: Bool
    private var ended = false
    private let context = CIContext()
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private var stream: SCStream?
    private var streamStopped = false
    private var gate = FrameGate()
    private var sequence = 0
    private var rawTime: UInt64 = 0
    private var lastImageAt = -Double.infinity
    private var revision = 0
    private var nextAttempt = 1
    private var lastReason = ""
    private var marker: Marker?
    private var clock: Timer?
    private var notifications: [NSObjectProtocol] = []

    init(target: CaptureTarget, exchange: Exchange, trace: Trace, trial: Bool, exitOnEnd: Bool = true) {
        self.target = target
        self.exchange = exchange
        self.trace = trace
        self.trial = FocusTrial(requested: trial)
        self.exitOnEnd = exitOnEnd
    }

    @discardableResult
    @MainActor func start(recordPanelTo url: URL? = nil) async throws -> (() async throws -> Void)? {
        try exchange.write(target.identity, to: "target.json")
        trace.record("source", environment().merging([
            "device": target.identity.device.uuidString, "pid": target.identity.pid,
            "launched": target.identity.launched.timeIntervalSince1970, "window": target.identity.window,
            "generation": target.identity.generation.uuidString, "axWitness": (target as? SafariTarget)?.witness != nil,
            "destroyObserver": (target as? SafariTarget)?.observesDestruction == true,
            "trialRequested": trial.requested, "sourceLabel": target.label
        ]) { a, _ in a })
        let center = NSWorkspace.shared.notificationCenter
        if target is SafariTarget {
            for name in [NSWorkspace.didHideApplicationNotification, NSWorkspace.didUnhideApplicationNotification] {
                notifications.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                    let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                    guard let self, let safari = self.target as? SafariTarget,
                          app?.processIdentifier == safari.identity.pid else { return }
                    safari.hiddenByNotification = note.name == NSWorkspace.didHideApplicationNotification
                    self.tick()
                })
            }
        }
        notifications.append(center.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification,
                                                object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.trace.record("sourceSpaceChanged")
            if self.trial.hasArmed { self.trial.stop("源机切换了 Space") }
            self.gate.observe(.uncertain, at: mach_absolute_time())
            self.tick()
        })
        notifications.append(center.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                                object: nil, queue: .main) { [weak self] note in
            guard let self else { return }
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let isNotes = app?.bundleIdentifier == "com.apple.Notes"
            self.trace.record("sourceFocus", ["notes": isNotes])
            if self.trial.hasArmed && !isNotes { self.trial.stop("源机焦点离开备忘录") }
            self.tick()
        })
        let config = SCStreamConfiguration()
        let size = target.size
        guard size.width > 0, size.height > 0 else { throw ProbeError("窗口尺寸不可用。") }
        let scale = min(1, 720 / max(size.width, size.height))
        config.width = max(2, Int(size.width * scale))
        config.height = max(2, Int(size.height * scale))
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.minimumFrameInterval = CMTime(value: 1, timescale: 6)
        config.queueDepth = 3
        config.showsCursor = false
        config.capturesAudio = false
        config.ignoreShadowsSingleWindow = true
        if #available(macOS 14.2, *) { config.includeChildWindows = false }
        config.preservesAspectRatio = true
        let stream = SCStream(filter: SCContentFilter(desktopIndependentWindow: target.original),
                              configuration: config, delegate: self)
        self.stream = stream
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: .main)
        var finishMovie: (() async throws -> Void)?
        if let url {
            guard #available(macOS 15, *), target.original.owningApplication?.processID == getpid() else {
                throw ProbeError("面板录像需要 macOS 15 及本进程的测试窗口。")
            }
            finishMovie = try addPanelMovie(to: stream, at: url)
        }
        tick()
        try await stream.startCapture()
        if finishMovie != nil { trace.record("movieStarted") }
        clock = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(clock!, forMode: .common)
        return finishMovie
    }

    private func observe() {
        let current = target.visibility()
        let next = streamStopped && !current.ended ? Visibility.uncertain : current
        if gate.visibility != next {
            gate.observe(next, at: mach_absolute_time())
            lastImageAt = -.infinity
            trace.record("visibility", ["state": gate.visibility.rawValue, "rawSeq": sequence])
            if trial.hasArmed && next != .visible { trial.stop("目标窗口状态变化") }
        }
    }

    private var hasRecentImage: Bool { gate.image != nil && ProcessInfo.processInfo.systemUptime - lastImageAt < 2 }
    private var fresh: Bool { gate.visibility == .visible && hasRecentImage }

    private func reason() -> String {
        switch gate.visibility {
        case .closed: return "窗口已关闭 · 请重新选择"
        case .quit: return "源应用已退出 · 请重新选择"
        case .hidden: return "源应用已隐藏 · 等源机显示应用"
        case .minimized: return "源窗口已最小化 · 等源机从 Dock 还原"
        case .offDesktop:
            return hasRecentImage ? "只读 · 窗口不在当前桌面，按有效新帧刷新" : "只读 · 窗口不在当前桌面，画面暂停"
        case .uncertain:
            if let safari = target as? SafariTarget {
                if !CGPreflightScreenCaptureAccess() { return "源机缺少录屏权限 · 请在源机检查授权" }
                if safari.needsReselection { return "只读 · 无法确认仍是原窗口，请在源机重新选择" }
            }
            return "只读 · 原窗口状态待确认"
        case .visible:
            if !fresh { return "只读 · 等待有效新帧，窗口状态待确认" }
            if !AXIsProcessTrusted() { return "只读 · 缺少辅助功能权限" }
            return trial.reason
        }
    }

    private func tick() {
        guard !ended else { return }
        if let next = try? exchange.read("case.json", Marker.self), next != marker {
            marker = next
            trace.record("mark", ["case": next.name, "id": next.id.uuidString, "rawSeq": sequence])
        }
        if FileManager.default.fileExists(atPath: exchange.file("fault.json").path) {
            trial.stop("观察者报告误投或焦点异常")
        }
        observe()
        if let safari = target as? SafariTarget { trial.check(safari, visibleAndFresh: fresh) }
        do {
            try consumeAttempts()
            let message = reason()
            revision += 1
            let snapshot = Snapshot(target: target.identity, sourceLabel: target.label, revision: revision,
                                    sourceUptime: ProcessInfo.processInfo.systemUptime,
                                    visibility: gate.visibility, rawSequence: sequence, shownSequence: gate.shownSequence,
                                    displayTime: gate.shownSequence == nil ? nil : gate.lastDisplayTime,
                                    image: gate.image, reason: message, grant: fresh ? trial.grant : nil, marker: marker)
            try exchange.write(snapshot, to: "state.json")
            if lastReason != message {
                trace.record("sourceStatus", ["reason": message, "rawSeq": sequence])
                print(message)
                lastReason = message
            }
            if gate.visibility.ended {
                // Leave a terminal snapshot for a receiver that polls after shutdown.
                clock?.invalidate()
                ended = true
                if exitOnEnd { exit(0) }
            }
        } catch { fail("停止本次采集：\(error.localizedDescription)") }
    }

    private func consumeAttempts() throws {
        // Return to the run loop between events so focus/Space/destruction notifications can run.
        if FileManager.default.fileExists(atPath: exchange.file("attempt-\(nextAttempt).json").path) {
            let request = try exchange.read("attempt-\(nextAttempt).json", Attempt.self)
            let focus = try? exchange.read("focus.json", ReceiverFocus.self)
            observe()
            let safari = target as? SafariTarget
            if let safari { trial.check(safari, visibleAndFresh: fresh) }
            var rejection = request.rejection(target: target.identity, grant: trial.grant,
                                              focus: focus?.id, now: ProcessInfo.processInfo.systemUptime)
            if request.sequence != nextAttempt { rejection = "事件序号不匹配" }
            if request.gesture == .stop {
                trial.stop("观察者报告误投或焦点异常")
                rejection = trial.reason
            }
            let delivery = rejection == nil ? safari.flatMap { trial.send(request, to: $0) } : nil
            if rejection == nil && delivery == nil {
                rejection = trial.grant == nil ? trial.reason : "无法在测试内容区域投递"
            }
            trace.record(delivery == nil ? "denied" : "delivered", [
                "attempt": nextAttempt, "gesture": request.gesture.rawValue,
                "channel": delivery?.channel ?? "", "detail": delivery?.detail ?? "",
                "reason": rejection ?? "待两端核对实际落点", "rawSeq": sequence
            ])
            nextAttempt += 1
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async {
            self.streamStopped = true
            self.trace.record("streamStopped", ["code": (error as NSError).code])
            self.tick()
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard !ended, type == .screen, sample.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]], let info = attachments.first,
              let value = info[.status] as? Int, let status = SCFrameStatus(rawValue: value) else { return }
        guard status == .complete || status == .started, let buffer = sample.imageBuffer,
              let time = info[.displayTime] as? UInt64, time > rawTime else {
            trace.record("sample", ["status": value, "rawSeq": sequence])
            return
        }
        observe()
        sequence += 1
        rawTime = time
        let previous = gate.image
        let published = gate.accept(sequence: sequence, displayTime: time) {
            context.jpegRepresentation(of: CIImage(cvPixelBuffer: buffer), colorSpace: colorSpace)
        }
        var row: [String: Any] = ["rawSeq": sequence, "displayMachTime": time, "published": published,
                                  "state": gate.visibility.rawValue]
        if published, let previous { row["jpegChanged"] = previous != gate.image }
        trace.record("frame", row)
        if published { lastImageAt = ProcessInfo.processInfo.systemUptime }
        tick()
    }
}
