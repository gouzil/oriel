import AppKit
import ApplicationServices
import ScreenCaptureKit

let titleA = "Oriel Fixed A"
let titleB = "Oriel Fixed B"

func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var result: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success else { return nil }
    return result
}

func axElement(_ element: AXUIElement, _ name: String) -> AXUIElement? {
    guard let value = attribute(element, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
    return (value as! AXUIElement)
}

func bounds(_ window: AXUIElement) -> CGRect? {
    guard let position = attribute(window, kAXPositionAttribute),
          let size = attribute(window, kAXSizeAttribute),
          CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
    var point = CGPoint.zero
    var extent = CGSize.zero
    guard AXValueGetValue(position as! AXValue, .cgPoint, &point),
          AXValueGetValue(size as! AXValue, .cgSize, &extent) else { return nil }
    return CGRect(origin: point, size: extent)
}

func testWindows() async throws -> [SCWindow] {
    guard CGPreflightScreenCaptureAccess() else { throw ProbeError("源端录屏权限未授予，无法采集 Safari。") }
    let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
    return content.windows.filter {
        $0.windowLayer == 0 && $0.owningApplication?.bundleIdentifier == "com.apple.Safari" &&
            ($0.title == titleA || $0.title == titleB)
    }
}

func processStart(_ pid: pid_t) -> Date? {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout.size(ofValue: info))
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
    return Date(timeIntervalSince1970: Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1e6)
}

protocol CaptureTarget: AnyObject {
    var original: SCWindow { get }
    var identity: Target { get }
    var label: String { get }
    var size: CGSize { get }
    func visibility() -> Visibility
}

// Resolve AX once. A later title, PID or window-number match cannot replace this witness.
final class SafariTarget: CaptureTarget {
    let label = "Safari A"
    var size: CGSize { original.frame.size }
    let identity: Target
    let original: SCWindow
    let process: NSRunningApplication
    let application: AXUIElement
    let witness: AXUIElement?
    private var observer: AXObserver?
    private var destroyed = false
    private var lostUnwitnessedWindow = false
    private var lastListing = -Double.infinity
    private var listingInFlight = false
    private var lastListedOffscreen = -Double.infinity
    var hiddenByNotification = false
    var observesDestruction: Bool { observer != nil }
    var needsReselection: Bool { lostUnwitnessedWindow }

    init(_ selected: SCWindow, candidates: [SCWindow]) throws {
        guard selected.title == titleA, let pid = selected.owningApplication?.processID,
              let app = NSRunningApplication(processIdentifier: pid), let launched = processStart(pid) else {
            throw ProbeError("无法绑定 Safari A 的进程实例。")
        }
        original = selected
        process = app
        let axApp = AXUIElementCreateApplication(pid)
        application = axApp
        identity = Target(device: localDevice(), pid: pid, launched: launched,
                          window: selected.windowID, generation: UUID())

        let windows = AXIsProcessTrusted() ? attribute(axApp, kAXWindowsAttribute) as? [AXUIElement] : nil
        let matches = (windows ?? []).filter {
            attribute($0, kAXTitleAttribute) as? String == titleA && bounds($0) == selected.frame
        }
        let scMatches = candidates.filter {
            $0.owningApplication?.processID == pid && $0.title == titleA && $0.frame == selected.frame
        }
        witness = matches.count == 1 && scMatches.count == 1 ? matches[0] : nil
        if let witness {
            var obs: AXObserver?
            let result = AXObserverCreate(pid, { _, element, notification, context in
                guard let context else { return }
                let target = Unmanaged<SafariTarget>.fromOpaque(context).takeUnretainedValue()
                if notification as String == kAXUIElementDestroyedNotification,
                   let original = target.witness, CFEqual(element, original) {
                    target.destroyed = true
                }
            }, &obs)
            if result == .success, let obs,
               AXObserverAddNotification(obs, witness, kAXUIElementDestroyedNotification as CFString,
                                         Unmanaged.passUnretained(self).toOpaque()) == .success {
                observer = obs
                CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .commonModes)
            }
        }
    }

    func visibility() -> Visibility {
        if process.isTerminated || (kill(identity.pid, 0) == -1 && errno == ESRCH) { return .quit }
        if destroyed { return .closed }
        guard let start = processStart(identity.pid) else { return .uncertain }
        if start != identity.launched { return .quit }
        guard CGPreflightScreenCaptureAccess() else { return .uncertain }
        let axTrusted = AXIsProcessTrusted()
        let trustedWitness = axTrusted ? witness : nil
        let hidden = axTrusted ? attribute(application, kAXHiddenAttribute) as? Bool : nil
        if process.isHidden || hiddenByNotification || hidden == true {
            if trustedWitness == nil { lostUnwitnessedWindow = true }
            return .hidden
        }
        let mini = trustedWitness.flatMap { attribute($0, kAXMinimizedAttribute) as? Bool }
        if mini == true { return .minimized }
        if trustedWitness != nil && mini == nil { return .uncertain }
        let rows = CGWindowListCopyWindowInfo(.optionIncludingWindow, identity.window) as? [[String: Any]]
        guard let row = rows?.first, row[kCGWindowOwnerPID as String] as? pid_t == identity.pid,
              row[kCGWindowName as String] as? String == titleA else {
            if trustedWitness == nil { lostUnwitnessedWindow = true }
            if !lostUnwitnessedWindow, mini == false, hidden == false, confirmedOffscreen() { return .offDesktop }
            return .uncertain
        }
        lastListedOffscreen = -.infinity
        if lostUnwitnessedWindow { return .uncertain }
        if row[kCGWindowIsOnscreen as String] as? Bool == true { return .visible }
        if trustedWitness == nil { lostUnwitnessedWindow = true }
        return mini == false && hidden == false ? .offDesktop : .uncertain
    }

    // CG may omit an off-Space window. Require positive SC and AX observations
    // before treating it as off-desktop. This lookup never changes the filter.
    private func confirmedOffscreen() -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        if !listingInFlight && now - lastListing > 0.5 {
            listingInFlight = true
            lastListing = now
            Task { @MainActor in
                let candidates = try? await testWindows()
                let match = candidates?.first {
                    $0.windowID == identity.window && $0.owningApplication?.processID == identity.pid &&
                        $0.title == titleA && !$0.isOnScreen
                }
                lastListedOffscreen = match == nil ? -.infinity : ProcessInfo.processInfo.systemUptime
                listingInFlight = false
            }
        }
        return now - lastListedOffscreen < 0.8
    }
}
