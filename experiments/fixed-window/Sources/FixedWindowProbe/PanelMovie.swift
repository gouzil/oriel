import AppKit
import ScreenCaptureKit

// Record only a window owned by this process. These clips accompany the AppKit
// control. The Safari focus trial uses two independently recorded test desktops.
@available(macOS 15, *)
private final class MovieDelegate: NSObject, SCRecordingOutputDelegate {
    let (end, continuation) = AsyncThrowingStream<Void, Error>.makeStream()

    func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) {
        continuation.finish()
    }

    func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: Error) {
        continuation.finish(throwing: error)
    }
}

@available(macOS 15, *)
@MainActor func addPanelMovie(to stream: SCStream, at url: URL, stopStreamOnFinish: Bool = false) throws -> () async throws -> Void {
    let file = SCRecordingOutputConfiguration()
    file.outputURL = url
    let delegate = MovieDelegate()
    let output = SCRecordingOutput(configuration: file, delegate: delegate)
    try stream.addRecordingOutput(output)
    return {
        if stopStreamOnFinish {
            try await stream.stopCapture()
        } else {
            try stream.removeRecordingOutput(output)
        }
        for try await _ in delegate.end {}
    }
}

@available(macOS 15, *)
@MainActor func recordPanelWindow(_ window: SCWindow, to url: URL) async throws -> () async throws -> Void {
    guard window.owningApplication?.processID == getpid() else { throw ProbeError("无法录制本进程的实验窗口。") }
    let config = SCStreamConfiguration()
    config.width = max(2, Int(window.frame.width) / 2 * 2)
    config.height = max(2, Int(window.frame.height) / 2 * 2)
    config.minimumFrameInterval = CMTime(value: 1, timescale: 12)
    config.ignoreShadowsSingleWindow = true
    config.showsCursor = false
    config.capturesAudio = false
    let stream = SCStream(filter: SCContentFilter(desktopIndependentWindow: window), configuration: config, delegate: nil)
    let finishMovie = try addPanelMovie(to: stream, at: url, stopStreamOnFinish: true)
    try await stream.startCapture()
    return finishMovie
}
