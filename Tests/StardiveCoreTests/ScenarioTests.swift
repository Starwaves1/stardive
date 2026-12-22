import CoreGraphics
import Foundation
import Testing
@testable import StardiveCore

/// The review's failure stories, played through Stardive's decisions end to end.
struct ScenarioTests {
    let t0 = Date(timeIntervalSince1970: 1_000_000)
    let p = CGPoint(x: 400, y: 300)

    @Test func formFillingStopsOnASpokenNoStop() {
        var c = Conductor()
        let r1 = c.heard("fill in the shipping form", at: t0)
        #expect(r1 == .startNew("fill in the shipping form"))
        c.toolStarted(at: t0 + 1)
        let r2 = c.heard("No, stop, stop!", at: t0 + 2)
        #expect(r2 == .stop)
        c.stopped(pointer: p, at: t0 + 2)
        #expect(!c.lifecycle.isActive)
        let r3 = c.heard("yes", at: t0 + 3)
        #expect(r3 == .bareAnswer)
    }

    @Test func answeringAStaleQuestionDoesNotStartABlindTask() {
        var c = Conductor(lifecycle: TaskLifecycle(replyWindow: 180))
        _ = c.heard("tidy up the chat", at: t0)
        _ = c.finished("Delete the full one?", pointer: p, at: t0 + 5)
        let closed = c.expireIfQuiet(at: t0 + 245)
        #expect(closed)
        #expect(c.replies.current == nil)
        let r4 = c.heard("yes", at: t0 + 246)
        #expect(r4 == .bareAnswer)
        let r5 = c.heard("delete the full screenshot from the chat", at: t0 + 250)
        #expect(r5 == .startNew("delete the full screenshot from the chat"))
    }

    @Test func answeringALiveQuestionReachesTheSameTask() {
        var c = Conductor()
        _ = c.heard("tidy up the chat", at: t0)
        _ = c.finished("Delete the full one?", pointer: p, at: t0 + 5)
        let r6 = c.heard("yes", at: t0 + 20)
        #expect(r6 == .followUp("yes"))
        #expect(c.lifecycle.phase == .working)
    }

    @Test func passwordPageWarnsThatEscEscIsOffAndSpeechStillStops() {
        var c = Conductor()
        _ = c.heard("log in to my bank", at: t0)
        c.secureInput(true, pointer: p, at: t0 + 3)
        #expect(c.replies.current?.bubble.text == Conductor.secureInputNotice)
        let r1 = c.heard("stop", at: t0 + 4)
        #expect(r1 == .stop)
    }

    @Test func escTwiceStopsATaskOrClearsTheScreen() {
        var c = Conductor()
        _ = c.heard("open safari", at: t0)
        let r8 = c.escapeTwice(listening: false)
        #expect(r8 == .stop)
        c.stopped(pointer: p, at: t0 + 1)
        let r9 = c.escapeTwice(listening: false)
        #expect(r9 == .clearScreen)
        #expect(c.replies.current == nil)
        let r10 = c.escapeTwice(listening: true)
        #expect(r10 == .stop)
    }

    @Test func aFinishedTaskLeavesItsAnswerForTenSeconds() {
        var c = Conductor()
        _ = c.heard("what's the weather", at: t0)
        _ = c.finished("Sunny, 21°.", pointer: p, at: t0 + 4)
        c.replies.expire(at: t0 + 13.9)
        #expect(c.replies.current?.bubble.text == "Sunny, 21°.")
        c.replies.expire(at: t0 + 14)
        #expect(c.replies.current == nil)
    }
}

struct StopRaceTests {
    let t0 = Date(timeIntervalSince1970: 1_000_000)

    /// The user speaks a follow-up, then presses Esc Esc while its screenshot is still being taken; the send then fails.
    @Test func aFollowUpFailingAfterAStopIsNotRestarted() {
        var c = Conductor()
        _ = c.heard("fill in the form", at: t0)
        let followUp = c.heard("use the work address", at: t0 + 1)
        #expect(followUp == .followUp("use the work address"))
        let task = c.taskNumber
        c.stopped(pointer: .zero, at: t0 + 1.1)
        #expect(!c.mayRetry(sentIn: task))
    }

    @Test func aFollowUpFailingOnADeadSessionIsRetried() {
        var c = Conductor()
        _ = c.heard("fill in the form", at: t0)
        _ = c.heard("use the work address", at: t0 + 1)
        #expect(c.mayRetry(sentIn: c.taskNumber))
    }

    /// claude exits and exited() runs before the follow-up's send fails: the user's words start a new task.
    @Test func aFollowUpFailingAfterClaudeExitedIsRetriedAsANewTask() {
        var c = Conductor()
        _ = c.heard("fill in the form", at: t0)
        _ = c.heard("use the work address", at: t0 + 1)
        let task = c.taskNumber
        c.sessionExited()
        #expect(c.mayRetry(sentIn: task))
        c.sessionExited()
        let r2 = c.heard("use the work address", at: t0 + 2)
        #expect(r2 == .startNew("use the work address"))
    }

    /// The user speaks while the first message waits to be read; it times out and the task couldn't start.
    @Test func aFollowUpQueuedBehindAFirstSendThatTimedOutIsRetried() {
        var c = Conductor()
        _ = c.heard("fill in the form", at: t0)
        _ = c.heard("use the work address", at: t0 + 1)
        let task = c.taskNumber
        c.couldNotStart()
        #expect(c.mayRetry(sentIn: task))
    }

    @Test func aFollowUpFailingAfterANewerTaskStartedIsDropped() {
        var c = Conductor()
        _ = c.heard("fill in the form", at: t0)
        _ = c.heard("use the work address", at: t0 + 1)
        let task = c.taskNumber
        c.sessionExited()
        _ = c.heard("open the calendar", at: t0 + 2)
        #expect(!c.mayRetry(sentIn: task))
    }

    @Test func aFollowUpFailingAfterTheCallEndedIsDropped() {
        var c = Conductor()
        c.startCall()
        _ = c.heard("fill in the form", at: t0)
        _ = c.heard("use the work address", at: t0 + 1)
        let task = c.taskNumber
        let hadSession = c.endCall()
        #expect(hadSession)
        #expect(!c.mayRetry(sentIn: task))
    }

    @Test func aFollowUpFailingAfterTheTaskWentQuietIsDropped() {
        var c = Conductor()
        _ = c.heard("fill in the form", at: t0)
        _ = c.finished("Done.", pointer: .zero, at: t0 + 1)
        let task = c.taskNumber
        let expired = c.expireIfQuiet(at: t0 + 1 + c.lifecycle.replyWindow + 1)
        #expect(expired)
        #expect(!c.mayRetry(sentIn: task))
    }
}

struct AnsweringNoTests {
    let t0 = Date(timeIntervalSince1970: 1_000_000)

    func asking() -> Conductor {
        var c = Conductor()
        _ = c.heard("tidy the chat", at: t0)
        _ = c.finished("Keep the original?", pointer: .zero, at: t0 + 1)
        return c
    }

    @Test func noAnswersAWaitingQuestion() {
        var c = asking()
        let no = c.heard("No.", at: t0 + 2)
        #expect(no == .followUp("No."))
    }

    @Test func stopStillStopsWhileAsking() {
        for phrase in ["stop", "stop it", "no, stop"] {
            var c = asking()
            let said = c.heard(phrase, at: t0 + 2)
            #expect(said == .stop, "\(phrase)")
        }
    }

    /// A bare "No" (often noise misheard by on-device recognition) goes to Claude as a follow-up; it never stops the task.
    @Test func noWithNoQuestionIsNotAStop() {
        var c = Conductor()
        _ = c.heard("fill in the form", at: t0)
        let no = c.heard("No", at: t0 + 1)
        #expect(no == .followUp("No"))
    }
}

struct SubtaskTests {
    let t0 = Date(timeIntervalSince1970: 1_000_000)

    @Test func aRunningSubtaskIsNeverStuckAndEscEscStillStopsIt() {
        var c = Conductor()
        _ = c.heard("write up the meeting notes", at: t0)
        c.subtaskRunning = true
        c.checkStall(pointer: .zero, at: t0 + 600)
        #expect(c.replies.current == nil)
        let r4 = c.escapeTwice(listening: false)
        #expect(r4 == .stop)
    }
}
