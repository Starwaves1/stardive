import Foundation
import Testing
@testable import StardiveCore

struct TaskLifecycleTests {
    let t0 = Date(timeIntervalSince1970: 1_000_000)

    @Test func firstSpeechStartsATaskAndLaterSpeechFollowsUp() {
        var life = TaskLifecycle()
        let first = life.route(speechAt: t0)
        let second = life.route(speechAt: t0 + 5)
        #expect(first == .startNew)
        #expect(second == .followUp)
        #expect(life.phase == .working)
    }

    @Test func answerWithinReplyWindowGoesToSameSession() {
        var life = TaskLifecycle(replyWindow: 60)
        _ = life.route(speechAt: t0)
        life.taskFinished(at: t0 + 10)
        #expect(life.phase == .awaitingReply(since: t0 + 10))
        let routed = life.route(speechAt: t0 + 30)
        #expect(routed == .followUp)
        #expect(life.phase == .working)
    }

    @Test func quietSessionExpires() {
        var life = TaskLifecycle(replyWindow: 60)
        _ = life.route(speechAt: t0)
        life.taskFinished(at: t0)
        let early = life.expireIfQuiet(at: t0 + 59)
        let onTime = life.expireIfQuiet(at: t0 + 60)
        #expect(!early)
        #expect(onTime)
        #expect(life.phase == .idle)
        let routed = life.route(speechAt: t0 + 61)
        #expect(routed == .startNew)
    }

    @Test func lateSpeechAfterWindowStartsFreshEvenBeforeExpiryTimerFires() {
        var life = TaskLifecycle(replyWindow: 60)
        _ = life.route(speechAt: t0)
        life.taskFinished(at: t0)
        let routed = life.route(speechAt: t0 + 120)
        #expect(routed == .startNew)
    }

    @Test func stopIsFinalForThatSession() {
        var life = TaskLifecycle()
        _ = life.route(speechAt: t0)
        life.stop()
        life.sessionExited()
        life.taskFinished(at: t0 + 1)
        #expect(life.phase == .stopped)
        #expect(!life.isActive)
        let routed = life.route(speechAt: t0 + 2)
        #expect(routed == .startNew)
    }

    @Test func crashedSessionReturnsToIdle() {
        var life = TaskLifecycle()
        _ = life.route(speechAt: t0)
        life.sessionExited()
        #expect(life.phase == .idle)
        let routed = life.route(speechAt: t0 + 1)
        #expect(routed == .startNew)
    }
}

struct UtteranceTests {
    @Test func wholeShortStopsStop() {
        for text in ["Stop.", "stop stop", "stop please", "Stop it!", "please stop", "stop now", "wait, stop", "no, stop it",
                     "okay stop", "oh stop", "Oh, stop it", "stop stop stop stop stop stop", "Stop! Stop! Stop! Stop! Stop! Stop! Stop!",
                     "no no stop stop stop stop"] {
            #expect(Utterance.isStop(text), "\(text)")
        }
    }

    /// Only the word stop stops. A misheard two-letter "No" (or wait, cancel, never mind) is not a stop.
    @Test func onlyTheWordStopStops() {
        for text in ["No", "No!", "no no", "Wait", "cancel", "Never mind.", "nevermind", "don't", "Don’t!", "Hi", "So.", "Oh",
                     "no, the other one", "don't save it, close it", "wait for the page to load then click buy",
                     "stop the music", "stopwatch", "open Safari", "", "please", "hold on", "oh oh",
                     "no wait please just stop it now"] {
            #expect(!Utterance.isStop(text), "\(text)")
        }
    }
}

struct ConductorTests {
    let t0 = Date(timeIntervalSince1970: 1_000_000)

    @Test func spokenStopStopsWithoutReachingClaude() {
        var c = Conductor()
        let first = c.heard("open safari", at: t0)
        #expect(first == .startNew("open safari"))
        let second = c.heard("No, stop!", at: t0 + 1)
        #expect(second == .stop)
        #expect(c.lifecycle.phase == .working)
        c.stopped(pointer: .zero, at: t0 + 1)
        #expect(c.lifecycle.phase == .stopped)
        #expect(c.replies.current?.bubble.text == "Stopped.")
    }
}

struct SessionEndTests {
    let t0 = Date(timeIntervalSince1970: 1_000_000)

    func asking() -> Conductor {
        var c = Conductor(lifecycle: TaskLifecycle(replyWindow: 60))
        _ = c.heard("delete the old screenshot", at: t0)
        _ = c.finished("Delete the full one?", pointer: .zero, at: t0 + 1)
        return c
    }

    @Test func questionBubbleGoesWhenTheSessionEndsAnyWay() {
        var quiet = asking()
        let expired = quiet.expireIfQuiet(at: t0 + 61)
        #expect(expired)
        #expect(quiet.replies.current == nil)

        var crashed = asking()
        crashed.sessionExited()
        #expect(crashed.replies.current == nil)

        var stopped = asking()
        stopped.stopped(pointer: .zero, at: t0 + 2)
        #expect(stopped.replies.current?.bubble.text == "Stopped.")
    }

    @Test func bareAnswerAfterTheTaskEndedStartsNothing() {
        var c = asking()
        _ = c.expireIfQuiet(at: t0 + 61)
        let epoch = c.lifecycle.epoch
        for answer in ["yes", "Yeah.", "the second one", "that one", "ok"] {
            let speech = c.heard(answer, at: t0 + 62)
            #expect(speech == .bareAnswer, "\(answer)")
        }
        #expect(c.lifecycle.epoch == epoch)
        let full = c.heard("yes, delete the full screenshot in the chat", at: t0 + 63)
        #expect(full == .startNew("yes, delete the full screenshot in the chat"))
    }

    @Test func answerWhileTheQuestionIsLiveFollowsUp() {
        var c = asking()
        let speech = c.heard("yes", at: t0 + 5)
        #expect(speech == .followUp("yes"))
        #expect(c.replies.current == nil)
    }

    @Test func midTaskFollowUpKeepsTheTaskWorkingUntilItsOwnResult() {
        var c = Conductor(lifecycle: TaskLifecycle(replyWindow: 60))
        _ = c.heard("save the file", at: t0)
        _ = c.heard("call it hi", at: t0 + 1)
        _ = c.finished("Saved.", pointer: .zero, at: t0 + 2)
        #expect(c.lifecycle.phase == .working)
        c.activity(at: t0)
        let expired = c.expireIfQuiet(at: t0 + 500)
        #expect(!expired)
        #expect(c.lifecycle.phase == .working)
        _ = c.finished("Saved as hi.", pointer: .zero, at: t0 + 501)
        #expect(c.lifecycle.phase == .awaitingReply(since: t0 + 501))
    }

    @Test func followUpFoldedIntoTheRunningTurnStillEndsTheTask() {
        var c = Conductor(lifecycle: TaskLifecycle(replyWindow: 60))
        _ = c.heard("save the file", at: t0)
        _ = c.heard("call it hi", at: t0 + 1)
        _ = c.finished("Saved as hi.", pointer: .zero, at: t0 + 2)
        var expired = c.expireIfQuiet(at: t0 + 6)
        #expect(!expired)
        #expect(c.lifecycle.phase == .working)
        expired = c.expireIfQuiet(at: t0 + 7)
        #expect(!expired)
        #expect(c.lifecycle.phase == .awaitingReply(since: t0 + 2))
        expired = c.expireIfQuiet(at: t0 + 62)
        #expect(expired)
    }
}

struct StopWithoutKeysTests {
    let t0 = Date(timeIntervalSince1970: 1_000_000)

    func working() -> Conductor {
        var c = Conductor()
        _ = c.heard("fill in the form", at: t0)
        return c
    }

    @Test func secureInputIsAnnouncedOnceDuringATask() {
        var c = working()
        c.secureInput(true, pointer: .zero, at: t0)
        #expect(c.replies.current?.bubble.text == Conductor.secureInputNotice)
        c.replies.clear()
        c.secureInput(true, pointer: .zero, at: t0 + 1)
        #expect(c.replies.current == nil)
        c.secureInput(false, pointer: .zero, at: t0 + 2)
        c.secureInput(true, pointer: .zero, at: t0 + 3)
        #expect(c.replies.current?.bubble.text == Conductor.secureInputNotice)
        var idle = Conductor()
        idle.secureInput(true, pointer: .zero, at: t0)
        #expect(idle.replies.current == nil)
    }
}

struct RobustnessTests {
    let t0 = Date(timeIntervalSince1970: 1_000_000)

    @Test func leftButtonIsAlwaysLetGoUnlessHeIsHoldingIt() {
        #expect(HeldInput.release(physical: [], synthetic: []) == [.left])
        #expect(HeldInput.release(physical: [.left], synthetic: [.left]) == [])
        #expect(HeldInput.release(physical: [], synthetic: [.right]) == [.left, .right])
        #expect(HeldInput.release(physical: [.right], synthetic: [.right, .middle]) == [.left, .middle])
    }

    @Test func aSilentTaskSaysItSeemsStuckOnce() {
        var c = Conductor()
        _ = c.heard("open safari", at: t0)
        c.checkStall(pointer: .zero, at: t0 + 59)
        #expect(c.replies.current == nil)
        c.checkStall(pointer: .zero, at: t0 + 60)
        #expect(c.replies.current?.bubble.text == Conductor.stallNotice)
        c.replies.clear()
        c.checkStall(pointer: .zero, at: t0 + 120)
        #expect(c.replies.current == nil)
        c.activity(at: t0 + 121)
        c.checkStall(pointer: .zero, at: t0 + 180)
        #expect(c.replies.current == nil)
        c.checkStall(pointer: .zero, at: t0 + 181)
        #expect(c.replies.current?.bubble.text == Conductor.stallNotice)
    }

    @Test func noStallWhileWaitingForHim() {
        var c = Conductor()
        _ = c.heard("open safari", at: t0)
        _ = c.finished("Done.", pointer: .zero, at: t0 + 1)
        c.checkStall(pointer: .zero, at: t0 + 500)
        #expect(c.replies.current?.bubble.text == "Done.")
    }
}

struct FoldRuleTests {
    let t0 = Date(timeIntervalSince1970: 1_000_000)

    /// The review's case: the follow-up's own turn takes longer than 5 s to show its first event.
    @Test func aSlowFollowUpTurnReturnsTheTaskToWorking() {
        var c = Conductor(lifecycle: TaskLifecycle(replyWindow: 180))
        _ = c.heard("save the file", at: t0)
        _ = c.heard("call it hi", at: t0 + 1)
        _ = c.finished("Saved.", pointer: .zero, at: t0 + 2)
        _ = c.expireIfQuiet(at: t0 + 8)
        #expect(c.lifecycle.phase == .awaitingReply(since: t0 + 2))
        c.activity(at: t0 + 9)
        #expect(c.lifecycle.phase == .working)
    }

    @Test func recentActivityKeepsTheSessionOpen() {
        var c = Conductor(lifecycle: TaskLifecycle(replyWindow: 180))
        _ = c.heard("save the file", at: t0)
        _ = c.heard("call it hi", at: t0 + 1)
        _ = c.finished("Saved.", pointer: .zero, at: t0 + 2)
        _ = c.expireIfQuiet(at: t0 + 8)
        c.activity(at: t0 + 100)
        _ = c.finished("Saved as hi.", pointer: .zero, at: t0 + 101)
        let early = c.expireIfQuiet(at: t0 + 200)
        #expect(!early)
        let late = c.expireIfQuiet(at: t0 + 281)
        #expect(late)
    }
}
