import Foundation
import Testing
@testable import FixedWindowProbe

struct SessionTests {
    private let image = Data([42])

    @Test func testRestoreNeedsFrameCapturedAfterRestore() {
        var gate = FrameGate()
        gate.observe(.visible, at: 10)
        #expect((gate.accept(sequence: 1, displayTime: 11) { image }) == true)
        gate.observe(.minimized, at: 12)
        #expect(gate.shownSequence == 1)
        #expect((gate.accept(sequence: 2, displayTime: 13) { image }) == false)
        gate.observe(.visible, at: 15)
        #expect((gate.image) == nil)
        #expect((gate.accept(sequence: 3, displayTime: 14) { image }) == false)
        #expect((gate.accept(sequence: 4, displayTime: 16) { image }) == true)
    }

    @Test func testHideAmbiguityAndSpace() {
        var gate = FrameGate()
        gate.observe(.visible, at: 10)
        #expect((gate.accept(sequence: 1, displayTime: 11) { image }) == true)
        gate.observe(.hidden, at: 20)
        #expect((gate.image) == nil)
        #expect((gate.accept(sequence: 2, displayTime: 22) { image }) == false)
        gate.observe(.uncertain, at: 23)
        #expect((gate.visibility.ended) == false)
        gate.observe(.offDesktop, at: 24)
        #expect((gate.accept(sequence: 3, displayTime: 21) { image }) == false)
        #expect((gate.accept(sequence: 4, displayTime: 25) { image }) == true)
        #expect((gate.accept(sequence: 5, displayTime: 25) { image }) == false)
    }

    @Test func testCloseAndQuitAreTerminal() {
        for end in [Visibility.closed, .quit] {
            var gate = FrameGate()
            gate.observe(.visible, at: 1)
            #expect((gate.accept(sequence: 1, displayTime: 2) { image }) == true)
            gate.observe(end, at: 3)
            gate.observe(.visible, at: 4)
            #expect(gate.visibility == end)
            #expect((gate.image) == nil)
            #expect((gate.accept(sequence: 2, displayTime: 5) { image }) == false)
        }
    }

    @Test func staticContentCanHaveNewDisplayTimes() {
        var gate = FrameGate()
        gate.observe(.visible, at: 1)
        #expect((gate.accept(sequence: 1, displayTime: 2) { image }) == true)
        #expect((gate.accept(sequence: 2, displayTime: 3) { image }) == true)
        #expect(gate.shownSequence == 2)
        #expect((gate.accept(sequence: 3, displayTime: 4) { nil }) == false)
        #expect(gate.image == image)
        #expect(gate.visibility == .visible)
    }

    @Test func aReadOnlyChallengeCannotAuthorizeItself() {
        let target = Target(device: UUID(), pid: 10, launched: Date(), window: 21, generation: UUID())
        let focus = UUID()
        let challenge = Attempt(target: target, sequence: 1, focus: focus, grant: nil,
                                observedUptime: 10, gesture: .find, x: 0, y: 0)
        #expect(challenge.rejection(target: target, grant: nil, focus: focus, now: 10) != nil)
        #expect(challenge.rejection(target: target, grant: UUID(), focus: focus, now: 10) != nil)
    }

    @Test func testStaleFocusGrantAndWindowReuseRejectInput() {
        let target = Target(device: UUID(), pid: 11, launched: Date(), window: 42, generation: UUID())
        let focus = UUID(), grant = UUID()
        let input = Attempt(target: target, sequence: 1, focus: focus, grant: grant,
                            observedUptime: 10, gesture: .find, x: 0, y: 0)
        #expect((input.rejection(target: target, grant: grant, focus: focus, now: 11)) == nil)
        #expect((input.rejection(target: target, grant: nil, focus: focus, now: 11)) != nil)
        #expect((input.rejection(target: target, grant: UUID(), focus: focus, now: 11)) != nil)
        #expect((input.rejection(target: target, grant: grant, focus: nil, now: 11)) != nil)
        #expect((input.rejection(target: target, grant: grant, focus: UUID(), now: 11)) != nil)
        #expect((input.rejection(target: target, grant: grant, focus: focus, now: 12)) != nil)
        let replacement = Target(device: target.device, pid: target.pid, launched: target.launched,
                                 window: target.window, generation: UUID())
        #expect((input.rejection(target: replacement, grant: grant, focus: focus, now: 11)) != nil)
        let relaunched = Target(device: target.device, pid: target.pid, launched: .distantFuture,
                                window: target.window, generation: target.generation)
        #expect((input.rejection(target: relaunched, grant: grant, focus: focus, now: 11)) != nil)
    }
}
