import AppKit
import ApplicationServices
import Foundation

struct ProbeError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct Target: Codable, Equatable {
    let device: UUID
    let pid: pid_t
    let launched: Date
    let window: CGWindowID
    let generation: UUID
}

func localDevice() -> UUID {
    let key = "OrielFixedWindowLabDeviceID"
    if let value = UserDefaults.standard.string(forKey: key), let id = UUID(uuidString: value) { return id }
    let id = UUID()
    UserDefaults.standard.set(id.uuidString, forKey: key)
    return id
}

enum Visibility: String, Codable {
    case visible, minimized, hidden, offDesktop, uncertain, closed, quit
    var ended: Bool { self == .closed || self == .quit }
}

struct FrameGate {
    private(set) var visibility: Visibility = .uncertain
    private(set) var fence: UInt64 = 0
    private(set) var lastDisplayTime: UInt64 = 0
    private(set) var image: Data?
    private(set) var shownSequence: Int?

    mutating func observe(_ next: Visibility, at time: UInt64) {
        guard !visibility.ended, visibility != next else { return }
        visibility = next
        fence = time
        if next != .minimized {
            image = nil
            shownSequence = nil
        }
    }

    mutating func accept(sequence: Int, displayTime: UInt64, encode: () -> Data?) -> Bool {
        guard visibility == .visible || visibility == .offDesktop,
              displayTime > fence, displayTime > lastDisplayTime, let bytes = encode() else { return false }
        image = bytes
        shownSequence = sequence
        lastDisplayTime = displayTime
        return true
    }
}

struct Snapshot: Codable {
    let target: Target
    let sourceLabel: String
    let revision: Int
    let sourceUptime: Double
    let visibility: Visibility
    let rawSequence: Int
    let shownSequence: Int?
    let displayTime: UInt64?
    let image: Data?
    let reason: String
    let grant: UUID?
    let marker: Marker?
}

struct Marker: Codable, Equatable {
    let id: UUID
    let name: String
}

// Only the fixed vocabulary of the lab worksheet can enter a trial.
enum Gesture: String, Codable {
    case find, o, r, i, e, l, click, scrollUp, scrollDown, escape, stop
}

struct Attempt: Codable {
    let target: Target
    let sequence: Int
    let focus: UUID
    let grant: UUID?
    let observedUptime: Double
    let gesture: Gesture
    let x: Double
    let y: Double

    func rejection(target expected: Target, grant current: UUID?, focus active: UUID?, now: Double) -> String? {
        if target != expected { return "窗口实例已变" }
        if grant == nil || grant != current { return "没有本次试投授权" }
        if active != focus { return "接收窗口已失焦" }
        if !(0...1.5).contains(now - observedUptime) { return "输入已过期" }
        if !x.isFinite || !y.isFinite || !(0...1).contains(x) || !(0...1).contains(y) {
            return "位置超出投送窗口"
        }
        return nil
    }
}

struct ReceiverFocus: Codable { let id: UUID? }

struct Exchange {
    let directory: URL
    func file(_ name: String) -> URL { directory.appendingPathComponent(name) }
    func read<T: Decodable>(_ name: String, _: T.Type) throws -> T {
        try JSONDecoder().decode(T.self, from: Data(contentsOf: file(name)))
    }
    func write<T: Encodable>(_ value: T, to name: String) throws {
        try JSONEncoder().encode(value).write(to: file(name), options: .atomic)
    }
}

final class Trace {
    private let handle: FileHandle
    init(_ file: URL) throws {
        try Data().write(to: file, options: .withoutOverwriting)
        handle = try FileHandle(forWritingTo: file)
    }
    func record(_ event: String, _ fields: [String: Any] = [:]) {
        var row = fields
        row["event"] = event
        row["wall"] = Date().timeIntervalSince1970
        row["uptime"] = ProcessInfo.processInfo.systemUptime
        do {
            var data = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])
            data.append(10)
            try handle.write(contentsOf: data)
        } catch { fail("证据日志写入失败：\(error.localizedDescription)") }
    }
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

func environment() -> [String: Any] {
    func version(_ id: String) -> String {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id),
              let bundle = Bundle(url: url) else { return "unknown" }
        let short = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") ?? "?"
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") ?? "?"
        return "\(short) (\(build))"
    }
    return ["os": ProcessInfo.processInfo.operatingSystemVersionString,
            "safari": version("com.apple.Safari"), "notes": version("com.apple.Notes"),
            "screenCapture": CGPreflightScreenCaptureAccess(), "accessibility": AXIsProcessTrusted()]
}
