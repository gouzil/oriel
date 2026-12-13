import Foundation
import Testing
@testable import FixedWindowProbe

struct FocusTrialTests {
    // Revoking accessibility is something a user does in System Settings while a
    // session is already running: the trial has to drop to read-only, keep no
    // grant, and be able to arm again once the permission is back.
    @Test func testRevokedAccessibilityLeavesTheTrialReadOnly() {
        let trial = FocusTrial(requested: true)
        trial.isTrusted = { false }
        #expect(trial.requireAccessibility() == false)
        #expect(trial.grant == nil)
        #expect(trial.reason == "只读 · 缺少辅助功能权限")
        #expect(trial.hasArmed == false)
    }

    // A paused trial voids every outstanding gesture, so the receiver has to
    // start the round again instead of replaying a stale one.
    @Test func testPausedTrialReleasesItsGrant() {
        let trial = FocusTrial(requested: true)
        trial.pause("源机焦点离开备忘录")
        #expect(trial.grant == nil)
        #expect(trial.reason == "只读 · 源机焦点离开备忘录")
        #expect(trial.hasArmed == false)
    }

    @Test func testUnrequestedTrialNeverArms() {
        let trial = FocusTrial(requested: false)
        trial.pause("源机焦点离开备忘录")
        #expect(trial.reason == "只读 · 未开启焦点实验")
        #expect(trial.grant == nil)
    }
}
