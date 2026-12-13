import AppKit
import ScreenCaptureKit

let usage = """
window-probe preflight
window-probe list
window-probe source <new-run-directory> <Safari-A-window-ID> [--trial]
window-probe view <run-directory> [--record-panel]
window-probe mark <run-directory> <case-name>
window-probe panel-control <new-run-directory> [--record-panel]
"""
let args = Array(CommandLine.arguments.dropFirst())
let app = NSApplication.shared
var source: Source?
var viewer: Viewer?

func newRun(_ path: String) throws -> Exchange {
    let exchange = Exchange(directory: URL(fileURLWithPath: path, isDirectory: true))
    guard mkdir(exchange.directory.path, 0o700) == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    return exchange
}

switch args.first {
case "preflight" where args.count == 1:
    let data = try JSONSerialization.data(withJSONObject: environment(), options: [.sortedKeys])
    print(String(decoding: data, as: UTF8.self))
case "list" where args.count == 1:
    Task { @MainActor in
        do {
            for w in try await testWindows() {
                print("\(w.windowID)\t\(w.owningApplication?.processID ?? 0)\t\(w.title ?? "")")
            }
            exit(0)
        } catch { fail(error.localizedDescription) }
    }
    app.run()
case "source":
    guard (args.count == 3 || (args.count == 4 && args[3] == "--trial")), let id = UInt32(args[2]) else {
        fail(usage)
    }
    Task { @MainActor in
        do {
            let windows = try await testWindows()
            guard let window = windows.first(where: { $0.windowID == id && $0.title == titleA }) else {
                throw ProbeError("请选择 list 中的 Safari A 窗口 ID。")
            }
            let target = try SafariTarget(window, candidates: windows)
            let exchange = try newRun(args[1])
            let trace = try Trace(exchange.file("source.jsonl"))
            source = Source(target: target, exchange: exchange, trace: trace, trial: args.count == 4)
            try await source!.start()
        } catch { fail(error.localizedDescription) }
    }
    app.run()
case "view" where args.count == 2 || (args.count == 3 && args[2] == "--record-panel"):
    do {
        app.setActivationPolicy(.regular)
        viewer = try Viewer(exchange: Exchange(directory: URL(fileURLWithPath: args[1], isDirectory: true)))
        viewer!.show()
        if args.count == 3 {
            guard #available(macOS 15, *) else { fail("面板录像需要 macOS 15 或更高版本。") }
            Task { @MainActor in
                do { try await viewer!.recordPanel() }
                catch { fail(error.localizedDescription) }
            }
        }
        app.run()
    } catch { fail(error.localizedDescription) }
case "mark" where args.count == 3:
    do {
        let exchange = Exchange(directory: URL(fileURLWithPath: args[1], isDirectory: true))
        _ = try exchange.read("target.json", Target.self)
        try exchange.write(Marker(id: UUID(), name: args[2]), to: "case.json")
    } catch { fail(error.localizedDescription) }
case "panel-control" where args.count == 2 || (args.count == 3 && args[2] == "--record-panel"):
    guard #available(macOS 14.4, *) else { fail("本进程面板对照需要 macOS 14.4 或更高。") }
    Task { @MainActor in
        do { try await runPanelControl(newRun(args[1]), record: args.count == 3) }
        catch { fail(error.localizedDescription) }
    }
    app.run()
default: fail(usage)
}
