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

    @Test func stopAddressedToStardiveStops() {
        for text in ["Stardive, stop", "Hey Stardive, stop!", "Star dive, stop.", "ok Stardive, please stop", "Dive, stop", "Stop, Stardive."] {
            #expect(Utterance.isStop(text), "\(text)")
        }
        for text in ["Stardive", "Hey Stardive", "Stardive, stop the music", "Stardive, open Notes"] {
            #expect(!Utterance.isStop(text), "\(text)")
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

    @Test func stopByNameStopsATaskWithOrWithoutTheWakeWordSetting() {
        for wakeWord in [false, true] {
            var c = Conductor()
            c.startCall()
            c.requireWakeWord = wakeWord
            _ = c.heard("Stardive, open safari", at: t0)
            let stop = c.heard("Hey Stardive, stop", at: t0 + 1)
            #expect(stop == .stop)
        }
    }

    /// Words still being classified when the task is stopped or ended are dropped, not sent as a new task.
    @Test func wordsHeardBeforeAStopDontOutliveIt() {
        let ends: [(inout Conductor) -> Void] = [
            { $0.stopped(pointer: .zero, at: Date(timeIntervalSince1970: 1_000_002)) },
            { _ = $0.endCall() },
        ]
        for end in ends {
            var c = Conductor()
            c.startCall()
            _ = c.heard("check my mail", at: t0)
            c.ask(for: .claudeCode, reason: "x", at: t0 + 1)
            let task = c.taskNumber
            #expect(c.mayRetry(sentIn: task))
            end(&c)
            #expect(!c.mayRetry(sentIn: task))
        }
        var answered = Conductor()
        _ = answered.heard("check my mail", at: t0)
        answered.ask(for: .claudeCode, reason: "x", at: t0 + 1)
        let task = answered.taskNumber
        _ = answered.answerConnector(.no)
        #expect(answered.mayRetry(sentIn: task))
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

    /// The app redraws its panel only when a tick leaves something different.
    @Test func aTickWithNothingToNoticeChangesNothing() {
        var idle = Conductor()
        var busy = working()
        var asking = working()
        asking.grants.grant("claude_ai_Notion", .session)
        _ = asking.finished("Which one?", pointer: .zero, at: t0 + 1)
        for var c in [idle, busy, asking] {
            let before = c
            for second in stride(from: 2.0, through: 58, by: 2) {
                let expired = c.tick(secureInput: false, pointer: CGPoint(x: second, y: 0), at: t0 + second)
                #expect(!expired)
            }
            #expect(c == before)
        }

        _ = idle.tick(secureInput: true, pointer: .zero, at: t0)
        let on = idle
        _ = idle.tick(secureInput: true, pointer: .zero, at: t0 + 2)
        #expect(idle == on)
        #expect(on != Conductor())

        _ = busy.tick(secureInput: false, pointer: .zero, at: t0 + 60)
        #expect(busy.replies.current?.bubble.text == Conductor.stallNotice)
    }

    @Test func aTickStillNoticesSecureInputAndExpiresGrantsAndSessions() {
        var c = working()
        c.grants.grant("claude_ai_Notion", .session)
        _ = c.tick(secureInput: false, pointer: .zero, at: t0 + 2)
        _ = c.tick(secureInput: true, pointer: .zero, at: t0 + 4)
        #expect(c.replies.current?.bubble.text == Conductor.secureInputNotice)
        _ = c.finished("Done.", pointer: .zero, at: t0 + 10)
        let expired = [188.0, 190, 192].map { c.tick(secureInput: true, pointer: .zero, at: t0 + $0) }
        #expect(expired == [false, true, false])

        let idle = c
        _ = c.tick(secureInput: true, pointer: .zero, at: t0 + 4 * 3600 - 1)
        #expect(c == idle)
        #expect(c.grants.allows("claude_ai_Notion", always: []))
        _ = c.tick(secureInput: true, pointer: .zero, at: t0 + 4 * 3600)
        #expect(c != idle)
        #expect(!c.grants.allows("claude_ai_Notion", always: []))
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

    /// claude's own line, as captured from a claude that can't connect.
    @Test func aRetryLineIsRead() {
        let line = #"{"type":"system","subtype":"api_retry","attempt":2,"max_retries":10,"retry_delay_ms":1240,"error_status":null,"error":"unknown"}"#
        #expect(StreamJSON.events(fromLine: line) == [.retrying(attempt: 2, status: nil)])
        #expect(StreamJSON.events(fromLine: line.replacing("null", with: "529")) == [.retrying(attempt: 2, status: 529)])
    }

    @Test func anUnreachableProviderSaysSoAfterFiveSecondsUntilItAnswers() {
        var c = Conductor()
        _ = c.heard("open safari", at: t0)
        c.retrying(status: nil, pointer: .zero, at: t0 + 1)
        c.checkUnreachable(pointer: .zero, at: t0 + 5.9)
        #expect(c.replies.current == nil)
        c.checkUnreachable(pointer: .zero, at: t0 + 6)
        let shown = c.replies.current?.bubble
        #expect(shown?.text == "Provider unreachable.")
        c.retrying(status: nil, pointer: CGPoint(x: 500, y: 500), at: t0 + 60)
        #expect(c.replies.current?.bubble == shown)
        c.replies.expire(at: t0 + 120)
        c.checkStall(pointer: .zero, at: t0 + 120)
        #expect(c.replies.current?.bubble == shown)
        c.activity(at: t0 + 121)
        #expect(c.replies.current == nil)
        #expect(c.failure("Real error") == "Real error")
        c.checkUnreachable(pointer: .zero, at: t0 + 130)
        #expect(c.replies.current == nil)
    }

    @Test func aShortHiccupIsNeverMentioned() {
        var c = Conductor()
        _ = c.heard("open safari", at: t0)
        c.retrying(status: 529, pointer: .zero, at: t0 + 1)
        c.activity(at: t0 + 3)
        c.checkUnreachable(pointer: .zero, at: t0 + 6)
        #expect(c.replies.current == nil)
    }

    @Test func closingTheUnreachableBubbleKeepsItClosedUntilClaudeGivesUp() {
        var c = Conductor()
        _ = c.heard("open safari", at: t0)
        c.retrying(status: nil, pointer: .zero, at: t0)
        c.checkUnreachable(pointer: .zero, at: t0 + 5)
        c.replies.clear()
        c.retrying(status: nil, pointer: .zero, at: t0 + 20)
        #expect(c.replies.current == nil)
        _ = c.finished(c.failure("API Error: Connection error."), pointer: .zero, at: t0 + 180)
        #expect(c.replies.current?.bubble.text == Conductor.unreachable)
        c.activity(at: t0 + 181)
        #expect(c.replies.current?.bubble.text == Conductor.unreachable)
    }

    /// The lines of a claude that gives up, in order: its error comes as a message, then again as the result.
    @Test func claudesOwnErrorTextIsNotAReply() {
        let error = "API Error: Connection refused (ECONNREFUSED)"
        let message = #"{"type":"assistant","message":{"model":"<synthetic>","content":[{"type":"text","text":"\#(error)"}]}}"#
        let result = #"{"type":"result","subtype":"success","is_error":true,"result":"\#(error)","num_turns":1,"duration_ms":5}"#
        #expect(StreamJSON.events(fromLine: message).isEmpty)
        #expect(StreamJSON.events(fromLine: result) == [.finished(isError: true, result: error, turns: 1, durationMs: 5)])
    }

    @Test func aLimitKeepsClaudesOwnWordsAndStopClearsTheOutage() {
        var c = Conductor()
        _ = c.heard("open safari", at: t0)
        c.retrying(status: 429, pointer: .zero, at: t0)
        c.checkUnreachable(pointer: .zero, at: t0 + 5)
        #expect(c.replies.current?.bubble.text == Conductor.unreachable)
        #expect(c.failure("You've hit your limit") == "You've hit your limit")
        c.stopped(pointer: .zero, at: t0 + 6)
        #expect(c.replies.current?.bubble.text == "Stopped.")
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
