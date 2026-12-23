import Foundation
import Testing
@testable import StardiveCore

struct DoubleTapTests {
    func run(_ events: [DoubleTap.Event]) -> Int {
        var taps = DoubleTap()
        return events.filter { taps.feed($0) }.count
    }

    @Test func twoCleanQuickTapsToggle() {
        #expect(run([.down(0), .up(0.1), .down(0.3), .up(0.4)]) == 1)
        #expect(run([.down(0), .up(0.1), .down(0.3), .up(0.4), .down(0.6), .up(0.7)]) == 1)
        #expect(run([.down(0), .up(0.1), .down(0.3), .up(0.4), .down(0.6), .up(0.7), .down(0.9), .up(1.0)]) == 2)
    }

    @Test func slowSecondTapOrAHeldKeyDoesNothing() {
        #expect(run([.down(0), .up(0.1), .down(0.55), .up(0.6)]) == 0)
        #expect(run([.down(0), .up(0.3), .down(0.4), .up(0.5)]) == 0)
        #expect(run([.down(0), .up(0.1), .down(0.3), .up(0.6)]) == 0)
    }

    @Test func shortcutsAndOtherModifiersBreakIt() {
        #expect(run([.down(0), .other, .up(0.1), .down(0.3), .up(0.4)]) == 0)
        #expect(run([.down(0), .up(0.1), .other, .down(0.3), .up(0.4)]) == 0)
        #expect(run([.down(0), .up(0.1), .down(0.3), .other, .up(0.4)]) == 0)
        #expect(run([.other, .other, .other, .other]) == 0)
    }

    @Test func hotkeyIsRightCommandByDefaultAndRebindable() {
        #expect(StardiveConfig().callHotkey == .rightCommand)
        #expect(CallHotkey.rightCommand.key! == (54, 0x10))
        #expect(StardiveConfig(parsing: "call_hotkey = right_control").callHotkey == .rightControl)
        #expect(StardiveConfig(parsing: "call_hotkey = right_option").callHotkey == .rightCommand)
        #expect(StardiveConfig(parsing: "call_hotkey = off").callHotkey.key == nil)
        #expect(StardiveConfig(parsing: "call_silence = 1.2").callSilence == 1.2)
        #expect(StardiveConfig(parsing: "call_silence = 0.01").callSilence == 0.4)
    }
}

struct SegmenterTests {
    let t0 = Date(timeIntervalSince1970: 1_000_000)

    @Test func anUtteranceEndsAfterNinetyHundredthsOfQuiet() {
        var s = UtteranceSegmenter()
        s.heard("open", at: t0)
        s.heard("open safari", at: t0 + 0.4)
        #expect(s.finished(at: t0 + 1.2) == nil)
        #expect(s.partial == "open safari")
        #expect(s.finished(at: t0 + 1.3) == "open safari")
        #expect(s.partial.isEmpty)
        #expect(s.finished(at: t0 + 10) == nil)
    }

    @Test func aRepeatedPartialIsNotNewSpeech() {
        var s = UtteranceSegmenter(silence: 0.9)
        s.heard("open safari", at: t0)
        s.heard("open safari", at: t0 + 0.8)
        #expect(s.finished(at: t0 + 0.95) == "open safari")
    }

    @Test func pausesInsideAnUtteranceKeepEarlierSegments() {
        var s = UtteranceSegmenter(silence: 1.5)
        s.heard("Move Spotify to the other monitor.", segmentEnded: true, at: t0)
        s.heard("And make it", at: t0 + 1.0)
        s.heard("And make it full screen.", at: t0 + 1.4)
        #expect(s.finished(at: t0 + 2.95) == "Move Spotify to the other monitor. And make it full screen.")
    }
}

struct CallRoutingTests {
    let t0 = Date(timeIntervalSince1970: 1_000_000)

    func onCall() -> Conductor {
        var c = Conductor()
        c.startCall()
        return c
    }

    @Test func speechWhileWorkingFollowsUpOnTheSameSession() {
        var c = onCall()
        let first = c.heard("open spotify", at: t0)
        let second = c.heard("actually play jazz", at: t0 + 2)
        #expect(first == .startNew("open spotify"))
        #expect(second == .followUp("actually play jazz"))
    }

    @Test func theSessionLastsTwoQuietMinutesOnACall() {
        var c = onCall()
        _ = c.heard("open spotify", at: t0)
        _ = c.finished("Playing.", pointer: .zero, at: t0 + 5)
        let expired = c.expireIfQuiet(at: t0 + 100)
        #expect(!expired)
        let later = c.heard("skip this song", at: t0 + 104)
        #expect(later == .followUp("skip this song"))
        _ = c.finished("Skipped.", pointer: .zero, at: t0 + 106)
        let gone = c.expireIfQuiet(at: t0 + 226)
        #expect(gone)
        let fresh = c.heard("open mail", at: t0 + 227)
        #expect(fresh == .startNew("open mail"))
    }

    @Test func onlyAWholeShortStopStopsTheTask() {
        var c = onCall()
        _ = c.heard("fill in the form", at: t0)
        let inside = c.heard("no I said the work address", at: t0 + 1)
        #expect(inside == .followUp("no I said the work address"))
        #expect(c.heard("Never mind.", at: t0 + 2) == .followUp("Never mind."))
        let stop = c.heard("Stop.", at: t0 + 2)
        #expect(stop == .stop)
        c.stopped(pointer: .zero, at: t0 + 2)
        #expect(c.onCall)
    }

    @Test func sideTalkBareAnswersAreIgnoredOnACall() {
        var c = onCall()
        let yes = c.heard("yeah", at: t0)
        #expect(yes == .ignore)
        #expect(c.lifecycle.phase == .idle)
    }

    @Test func endCallEndsEverything() {
        var c = onCall()
        _ = c.heard("open spotify", at: t0)
        _ = c.finished("Which playlist?", pointer: .zero, at: t0 + 1)
        let end = c.heard("End the call, please.", at: t0 + 2)
        #expect(end == .endCall)
        let closed = c.endCall()
        #expect(closed)
        #expect(!c.onCall)
        #expect(!c.lifecycle.isActive)
        #expect(c.replies.current == nil)
        #expect(c.lifecycle.replyWindow == Conductor.normalReplyWindow)
        let again = c.endCall()
        #expect(!again)
        #expect(Utterance.isEndCall("hang up"))
        #expect(!Utterance.isEndCall("end the call with Sam at three"))
    }

    @Test func aSessionFromBeforeTheCallIsBriefedOnce() {
        var c = Conductor()
        _ = c.heard("open spotify", at: t0)
        c.startCall()
        guard case .followUp(let text) = c.heard("play jazz", at: t0 + 1) else {
            Issue.record("expected a follow-up")
            return
        }
        #expect(text.hasPrefix("(Stardive: You're on a hands-free call"))
        #expect(text.hasSuffix("play jazz"))
        let next = c.heard("louder", at: t0 + 2)
        #expect(next == .followUp("louder"))
    }

    @Test func callSessionsGetTheSideTalkRule() {
        let call = ClaudeCommand.arguments(mcpExecutable: "/x", mcpArguments: [], call: true)
        let plain = ClaudeCommand.arguments(mcpExecutable: "/x", mcpArguments: [])
        #expect(call.joined().contains("If a message isn't clearly addressed to you, do nothing"))
        #expect(!plain.joined().contains("hands-free call"))
    }

    @Test func listeningPausesDuringAnotherCallAndResumes() {
        var status = CallStatus.listening(partial: "open")
        #expect(status.otherCall(false) == nil)
        #expect(status.otherCall(true) == .pause)
        #expect(status == .paused)
        #expect(status.otherCall(true) == nil)
        #expect(status.otherCall(false) == .resume)
        #expect(status == .connecting)
        let connected = status.connected()
        #expect(connected)
        #expect(status == .listening(partial: ""))
        var off = CallStatus.off
        #expect(off.otherCall(true) == nil)
    }
}

/// A call the user was already on when the user started Stardive's (say a Discord channel the user sits in) is the user's choice: it doesn't
/// pause Stardive's call. The excuse is that app's alone, and it holds through a brief mute or device change; once the
/// app has been off the mic for `releaseAfter`, its next call pauses.
struct OtherCallWatchTests {
    let start = Date(timeIntervalSince1970: 1_000)

    /// One tick a second: the bundle ids on the mic at each tick.
    func pauses(_ atStart: [String], _ ticks: [[String]]) -> [Bool] {
        var watch = OtherCallWatch(presentAtStart: atStart, at: start)
        return ticks.enumerated().map { i, ids in watch.pauses(ids, at: start + TimeInterval(i + 1)) }
    }

    @Test func aCallAlreadyGoingAtStartDoesNotPause() {
        #expect(pauses(["discord"], [["discord"], ["discord"]]) == [false, false])
    }

    @Test func aCallThatStartsLaterPauses() {
        #expect(pauses([], [[], ["discord"], []]) == [false, true, false])
    }

    @Test func aBriefMuteKeepsTheExcuse() {
        let ticks: [[String]] = [["discord"], [], [], [], ["discord"]]
        #expect(pauses(["discord"], ticks) == [false, false, false, false, false])
    }

    @Test func theExcuseEndsAfterTheAppIsOffTheMicForTheReleaseTime() {
        let off = Array(repeating: [String](), count: Int(OtherCallWatch.releaseAfter))
        #expect(pauses(["discord"], [["discord"]] + off + [["discord"]]).last == true)
        let shorter = Array(off.dropLast(2))
        #expect(pauses(["discord"], [["discord"]] + shorter + [["discord"]]).last == false)
    }

    @Test func anotherAppJoiningLaterPauses() {
        #expect(pauses(["discord"], [["discord"], ["discord", "zoom"], ["discord"]]) == [false, true, false])
    }

    /// Processes with no bundle id are told apart by pid: one on the mic at start doesn't excuse a later one.
    @Test func anUnbundledProcessJoiningLaterPauses() {
        let first = AudioUser(pid: 41, bundleID: "", name: "", input: true)
        let later = AudioUser(pid: 42, bundleID: "", name: "", input: true)
        #expect(first.callKey != later.callKey)
        #expect(pauses([first.callKey], [[first.callKey], [first.callKey, later.callKey]]) == [false, true])
        let bundled = AudioUser(pid: 43, bundleID: "com.hnc.Discord", name: "Discord", input: true)
        #expect(bundled.callKey == "com.hnc.Discord")
    }
}

struct EndCallToolTests {
    func tools(onCall: Bool, overlay: RecordingOverlay) -> StardiveTools {
        StardiveTools(desktop: RecordingDesktop(), overlay: overlay, settle: .zero, seen: .testing, memory: nil, onCall: onCall, log: { _ in })
    }

    @Test func offeredOnlyInCallSessions() {
        let overlay = RecordingOverlay()
        #expect(tools(onCall: true, overlay: overlay).offered.contains { $0["name"] == "end_call" })
        #expect(!tools(onCall: false, overlay: overlay).offered.contains { $0["name"] == "end_call" })
        #expect(!StardiveTools.definitions.contains { $0["name"] == "end_call" })
    }

    @Test func aNonCallSessionRefusesIt() async {
        let overlay = RecordingOverlay()
        await overlay.startCall()
        let out = await tools(onCall: false, overlay: overlay).call("end_call", ["reason": "the user said bye"])
        #expect(out.isError)
        #expect(out.content.first?["text"]?.string == "Error: this session isn't a call")
        #expect(await overlay.endedCall == nil)
    }

    @Test func inACallItHandsTheReasonToTheApp() async {
        let overlay = RecordingOverlay()
        let idle = await tools(onCall: true, overlay: overlay).call("end_call", ["reason": "the user said bye"])
        #expect(idle.isError)
        await overlay.startCall()
        let out = await tools(onCall: true, overlay: overlay).call("end_call", ["reason": "the user said bye"])
        #expect(!out.isError)
        #expect(await overlay.endedCall == "the user said bye")
        #expect(!out.content.contains { $0["type"] == "image" })
    }

    @Test func endingTheCallCleansUpAndTheBriefingSaysWhen() {
        var c = Conductor()
        c.startCall()
        _ = c.heard("open spotify", at: Date(timeIntervalSince1970: 0))
        let closed = c.endCall()
        #expect(closed && !c.onCall && !c.lifecycle.isActive)
        #expect(ClaudeCommand.callBriefing.contains("call end_call; never on your own initiative mid-task"))
    }
}

struct CallSpeechTests {
    let t0 = Date(timeIntervalSince1970: 0)

    @Test func aStopPhraseActsOnThePartialOnceItStands() {
        var s = CallSpeech()
        let fired1 = s.partial("stop", at: t0)
        #expect(!fired1)
        #expect(s.speaking)
        #expect(!s.due(at: t0 + 0.2))
        #expect(s.due(at: t0 + 0.3))
        let fired2 = s.partial("stop stop", at: t0 + 0.35)
        #expect(fired2)
        s.resolved()
        #expect(!s.speaking && !s.due(at: t0 + 5))
    }

    @Test func stopByNameActsOnThePartial() {
        for text in ["Stardive, stop", "Hey Stardive, stop"] {
            var speech = CallSpeech()
            _ = speech.partial("Stardive", at: t0)
            _ = speech.partial(text, at: t0 + 1)
            #expect(speech.due(at: t0 + 1.3), "\(text)")
        }
    }

    @Test func aStopThatGrowsIntoARequestDoesNotFire() {
        var s = CallSpeech()
        _ = s.partial("stop", at: t0)
        let fired3 = s.partial("stop the music", at: t0 + 0.15)
        #expect(!fired3)
        #expect(!s.due(at: t0 + 1))
        let fired4 = s.partial("no I said the work address", at: t0 + 2)
        #expect(!fired4)
    }

    @Test func inputIsHeldFromTheFirstWordUntilTheUtteranceResolves() {
        var s = CallSpeech()
        #expect(!s.speaking)
        _ = s.partial("open", at: t0)
        #expect(s.speaking)
        _ = s.partial("open safari", at: t0 + 0.4)
        #expect(s.speaking)
        s.resolved()
        #expect(!s.speaking)
    }
}

struct DictationAndWakeWordTests {
    let t0 = Date(timeIntervalSince1970: 0)

    @Test func dictationPausesTheCallAndAnotherCallWins() {
        var s = CallStatus.listening(partial: "")
        #expect(s.update(otherCall: false, dictating: true) == .pause)
        #expect(s == .dictating)
        #expect(s.pausedText == "Paused while you dictate")
        #expect(s.update(otherCall: true, dictating: true) == nil)
        #expect(s == .paused)
        #expect(s.update(otherCall: false, dictating: false) == .resume)
        #expect(s == .connecting)
    }

    @Test func wisprOrMacDictationOnTheMicCountsAsDictating() {
        #expect(CallDetector.dictating(among: [AudioUser(pid: 5, bundleID: "com.electron.wispr-flow.helper", name: "Wispr", input: true)]))
        #expect(CallDetector.dictating(among: [AudioUser(pid: 6, bundleID: "com.apple.inputmethod.ironwood", name: "Dictation", input: true)]))
        #expect(!CallDetector.dictating(among: [AudioUser(pid: 5, bundleID: "com.electron.wispr-flow.helper", name: "Wispr", input: false)]))
        #expect(!CallDetector.dictating(among: [AudioUser(pid: 7, bundleID: "com.hnc.Discord", name: "Discord", input: true)]))
    }

    @Test func withTheWakeWordOnlyStardiveStartsATask() {
        #expect(StardiveSettings().callWakeWord == false)
        var c = Conductor()
        c.startCall()
        c.requireWakeWord = true
        let side = c.heard("let's get pizza tonight", at: t0)
        #expect(side == .ignore)
        let task = c.heard("Hey Stardive, open Spotify", at: t0 + 1)
        #expect(task == .startNew("open Spotify"))
        let sideTalk = c.heard("play jazz", at: t0 + 2)
        #expect(sideTalk == .ignore)
        let followUp = c.heard("Stardive, play jazz", at: t0 + 3)
        #expect(followUp == .followUp("play jazz"))
        let stop = c.heard("stop", at: t0 + 4)
        #expect(stop == .stop)
        #expect(Utterance.afterWakeWord("Stardive") == nil)
        #expect(Utterance.afterWakeWord("diver down") == nil)
        #expect(Utterance.afterWakeWord("ok stardive: what's on my calendar") == "what's on my calendar")
        #expect(Utterance.afterWakeWord("Hey Star Dive, open Notes") == "open Notes")
        #expect(Utterance.afterWakeWord("dive open Notes") == "open Notes")
        #expect(Utterance.isEndCall("star dive end call"))
    }

    func wakeWordCall() -> Conductor {
        var c = Conductor()
        c.startCall()
        c.requireWakeWord = true
        return c
    }

    func spoken(_ start: TimeInterval, _ end: TimeInterval) -> DateInterval {
        DateInterval(start: t0 + start, end: t0 + end)
    }

    @Test(arguments: ["Stardive", "Hey Stardive.", "ok star dive", "Stardive? Stardive!"])
    func theWakeWordAloneArmsWhatHeSaysNext(_ call: String) {
        var c = wakeWordCall()
        let alone = c.heard(call, at: t0)
        #expect(alone == .ignore)
        let task = c.heard("open Spotify", at: t0 + 3)
        #expect(task == .startNew("open Spotify"))
        let sideTalk = c.heard("pass the salt", at: t0 + 4)
        #expect(sideTalk == .ignore)
    }

    @Test func theWakeWordAloneIsForgottenAfterFiveSeconds() {
        var c = wakeWordCall()
        _ = c.heard("Stardive", at: t0)
        let late = c.heard("open Spotify", at: t0 + 5.1)
        #expect(late == .ignore)
    }

    @Test func aLongSentenceCountsFromWhenHeStartedIt() {
        var c = wakeWordCall()
        _ = c.heard("Stardive", spoken: spoken(0, 1), at: t0 + 1)
        let task = c.heard("open Spotify and play something slow", spoken: spoken(4, 11), at: t0 + 11)
        #expect(task == .startNew("open Spotify and play something slow"))
    }

    @Test func theWakeWordAgainAfterItselfIsNotPartOfTheRequest() {
        var c = wakeWordCall()
        _ = c.heard("Stardive", at: t0)
        let task = c.heard("Stardive, open Spotify", at: t0 + 2)
        #expect(task == .startNew("open Spotify"))
    }

    @Test func aStopOrTheEndOfTheCallForgetsTheWakeWord() {
        var stopped = wakeWordCall()
        _ = stopped.heard("Stardive", at: t0)
        stopped.stopped(pointer: .zero, at: t0 + 1)
        let afterStop = stopped.heard("open Spotify", at: t0 + 2)
        #expect(afterStop == .ignore)

        var ended = wakeWordCall()
        _ = ended.heard("Stardive", at: t0)
        _ = ended.endCall()
        ended.startCall()
        let nextCall = ended.heard("open Spotify", at: t0 + 2)
        #expect(nextCall == .ignore)
    }

    @Test func aRequestCutOffAtTheLimitContinuesWithoutTheWakeWord() {
        var c = wakeWordCall()
        let first = c.heard("Stardive, write to Sam that", spoken: spoken(0, 25), at: t0 + 25)
        #expect(first == .startNew("write to Sam that"))
        let rest = c.heard("we land at nine", spoken: spoken(25.5, 28), at: t0 + 28)
        #expect(rest == .followUp("we land at nine"))
        let sideTalk = c.heard("pass the salt", spoken: spoken(29, 30), at: t0 + 30)
        #expect(sideTalk == .ignore)
    }

    @Test func onlyACutOffRequestContinues() {
        var whole = wakeWordCall()
        _ = whole.heard("Stardive, open Spotify", spoken: spoken(0, 24.9), at: t0 + 24.9)
        let afterWhole = whole.heard("pass the salt", spoken: spoken(25.5, 26), at: t0 + 26)
        #expect(afterWhole == .ignore)

        var sideTalk = wakeWordCall()
        _ = sideTalk.heard("and then she said", spoken: spoken(0, 25), at: t0 + 25)
        let moreSideTalk = sideTalk.heard("that it rained", spoken: spoken(25.5, 26), at: t0 + 26)
        #expect(moreSideTalk == .ignore)
    }

    /// With a TV on, every utterance runs to the limit; one request mustn't let all of it through.
    @Test func endlessNoiseAfterARequestIsCarriedOnlyOnce() {
        var c = wakeWordCall()
        _ = c.heard("Stardive, open Spotify and now the weather", spoken: spoken(0, 25), at: t0 + 25)
        _ = c.heard("rain in the north", spoken: spoken(25.5, 50.5), at: t0 + 50.5)
        let third = c.heard("sun in the south", spoken: spoken(51, 76), at: t0 + 76)
        #expect(third == .ignore)
    }

    @Test func aFailedSendIsRetriedWithoutTheWakeWord() {
        var c = wakeWordCall()
        _ = c.heard("Stardive", at: t0)
        _ = c.heard("open Spotify", at: t0 + 2)
        c.sessionExited()
        let retry = c.heard("open Spotify", isRetry: true, at: t0 + 3)
        #expect(retry == .startNew("open Spotify"))
    }

    @Test func withoutTheWakeWordTheCallStaysOpen() {
        var c = Conductor()
        c.startCall()
        let task = c.heard("open Spotify", at: t0)
        #expect(task == .startNew("open Spotify"))
    }
}

struct CallRobustnessTests {
    let t0 = Date(timeIntervalSince1970: 0)

    @Test func anEndlessUtteranceEndsAfterTwentyFiveSeconds() {
        var s = UtteranceSegmenter(silence: 0.9)
        for i in 0..<60 { s.heard("and the music goes on " + String(repeating: "la ", count: i), at: t0 + Double(i) * 0.5) }
        #expect(s.finished(at: t0 + 24.9) == nil)
        #expect(s.finished(at: t0 + 25)?.hasPrefix("and the music goes on") == true)
        #expect(s.partial.isEmpty)
    }

    @Test func thePillSaysWhenItIsReconnecting() {
        #expect(CallStatus.reconnecting.pausedText == "Reconnecting…")
        var s = CallStatus.reconnecting
        #expect(s.update(otherCall: false, dictating: false) == nil)
    }
}

struct CallReconnectsTests {
    @Test func aMicThatKeepsFailingIsGivenUpAfterFourReconnects() {
        var reconnects = CallReconnects()
        let numbers = (0..<6).map { _ in reconnects.next() }
        #expect(numbers == [1, 2, 3, 4, nil, nil])
    }

    @Test func workingAgainStartsTheCountAfresh() {
        var reconnects = CallReconnects()
        for _ in 0..<3 { _ = reconnects.next() }
        reconnects.healthy()
        let numbers = (0..<5).map { _ in reconnects.next() }
        #expect(numbers == [1, 2, 3, 4, nil])
    }
}

/// Opening the mic can take seconds (a headset switching profile), so the call connects first and listens once it opens.
struct CallConnectingTests {
    @Test func theCallConnectsBeforeItListens() {
        var s = CallStatus.connecting
        #expect(s.pausedText == "Connecting…")
        #expect(s.isActive)
        #expect(!CallStatus.off.isActive)
        let change = s.update(otherCall: false, dictating: false)
        #expect(change == nil)
        let opened = s.connected()
        #expect(opened)
        #expect(s == .listening(partial: ""))
        var reconnecting = CallStatus.reconnecting
        let reopened = reconnecting.connected()
        #expect(reopened)
        #expect(reconnecting == .listening(partial: ""))
    }

    @Test func aHoldCantStartWhileTheCallConnects() {
        var c = Conductor()
        c.startCall()
        #expect(c.onCall)
        #expect(CallStatus.connecting.isActive)
    }

    @Test func anOpenThatLandsAfterTheCallEndedOrPausedIsDropped() {
        var ended = CallStatus.off
        let afterEnd = ended.connected()
        #expect(!afterEnd)
        #expect(ended == .off)
        var paused = CallStatus.paused
        let afterPause = paused.connected()
        #expect(!afterPause)
        #expect(paused == .paused)
        var listening = CallStatus.listening(partial: "hi")
        let twice = listening.connected()
        #expect(!twice)
        #expect(listening == .listening(partial: "hi"))
    }

    @Test func anotherCallWhileConnectingOrReconnectingPauses() {
        var s = CallStatus.connecting
        let otherCall = s.update(otherCall: true, dictating: false)
        #expect(otherCall == .pause)
        #expect(s == .paused)
        var r = CallStatus.reconnecting
        let dictation = r.update(otherCall: false, dictating: true)
        #expect(dictation == .pause)
        #expect(r == .dictating)
    }

    @Test func endingTheCallWhileConnectingInvalidatesTheOpen() {
        var c = Conductor()
        var attempts = CallAttempts()
        c.startCall()
        let open = attempts.begin()
        #expect(attempts.isCurrent(open))
        _ = c.endCall()
        attempts.invalidate()
        #expect(!c.onCall)
        #expect(!attempts.isCurrent(open))
    }

    @Test func aReconnectSupersedesAnOpenStillInFlight() {
        var attempts = CallAttempts()
        let first = attempts.begin()
        let waiting = attempts.begin()
        let second = attempts.begin()
        #expect(!attempts.isCurrent(first))
        #expect(!attempts.isCurrent(waiting))
        #expect(attempts.isCurrent(second))
        attempts.invalidate()
        #expect(!attempts.isCurrent(second))
    }
}
