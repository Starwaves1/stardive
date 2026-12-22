import CoreGraphics
import Foundation
import Testing
@testable import StardiveCore

/// Only Esc Esc, a spoken stop, or Stop end a task; the user's own mouse and keys never pause or interrupt Claude.
struct ManualStopTests {
    let t0 = Date(timeIntervalSince1970: 1_000_000)

    func working() -> Conductor {
        var c = Conductor()
        _ = c.heard("fill in the form", at: t0)
        return c
    }

    @Test func escEscStopsAWorkingTask() {
        var c = working()
        let r = c.escapeTwice(listening: false)
        #expect(r == .stop)
        c.stopped(pointer: .zero, at: t0 + 1)
        #expect(!c.lifecycle.isActive)
        #expect(c.replies.current?.bubble.text == "Stopped.")
    }

    @Test func escEscStopsAHoldEvenWithNoTask() {
        var c = Conductor()
        let r = c.escapeTwice(listening: true)
        #expect(r == .stop)
    }

    @Test func aSpokenStopStopsAWorkingTask() {
        var c = working()
        c.toolStarted(at: t0 + 1)
        let r = c.heard("stop", at: t0 + 2)
        #expect(r == .stop)
        c.stopped(pointer: .zero, at: t0 + 2)
        #expect(!c.lifecycle.isActive)
        #expect(c.inputHold() == nil)
    }

    /// Nothing but a request waiting for the user's answer holds input: a working task runs its whole turn and speaks.
    @Test func aTaskRunsItsWholeTurnAndItsResultIsShown() {
        var c = working()
        c.toolStarted(at: t0 + 1)
        #expect(c.inputHold() == nil)
        c.checkProgress(pointer: .zero, at: t0 + 1 + Conductor.progressDelay)
        #expect(c.replies.current?.bubble.text == Conductor.workingNotice)
        c.toolFinished(at: t0 + 3)
        _ = c.finished("Filled in.", pointer: .zero, at: t0 + 4)
        #expect(c.replies.current?.bubble.text == "Filled in.")
    }

    @Test func aConnectorRequestStillHoldsInput() {
        var c = working()
        c.ask(for: .claudeCode, reason: "write notes", at: t0 + 1)
        #expect(c.inputHold() == "waiting for the user's answer")
        _ = c.answerConnector(.no)
        #expect(c.inputHold() == nil)
    }

    @Test func aStopMidToolLeavesNoWorkingNoticeForLaterTasks() {
        var c = working()
        c.toolStarted(at: t0 + 1)
        c.stopped(pointer: .zero, at: t0 + 2)
        c.replies.clear()
        _ = c.heard("open safari", at: t0 + 10)
        c.checkProgress(pointer: .zero, at: t0 + 20)
        #expect(c.replies.current == nil)
    }

    @Test func aWorkingTaskEndsOnlyAfterTheQuietWindow() {
        var c = working()
        c.toolStarted(at: t0 + 1)
        let early = c.expireIfQuiet(at: t0 + 2)
        #expect(!early)
        #expect(c.lifecycle.isActive)
    }

    /// With secure input on, Esc Esc can't be heard: the notice says how to stop instead, never "click".
    @Test func theSecureInputNoticeNamesAStopThatStillWorks() {
        #expect(!Conductor.secureInputNotice.localizedCaseInsensitiveContains("click"))
        #expect(Conductor.secureInputNotice.localizedCaseInsensitiveContains("stop"))
    }
}
