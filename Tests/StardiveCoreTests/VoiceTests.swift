import CoreGraphics
import Foundation
import Testing
@testable import StardiveCore

@MainActor
final class FakePanel: CapturePanel {
    var events: [String] = []
    /// The pill is on screen (shown and not concealed).
    var visible = false
    var isKey = false
    var keyDelay: Duration? = .zero
    var text = ""
    var strays: [String] = []
    let clock: VirtualClock

    init(clock: VirtualClock) { self.clock = clock }

    func show(_ listener: Listener) {
        events.append("show \(listener.rawValue)")
        visible = true
    }

    func focus() {
        events.append("focus")
        guard let keyDelay else { return }
        Task { @MainActor in
            await clock.sleep(keyDelay)
            self.isKey = true
        }
    }

    func clearText() { text = "" }

    func conceal() {
        events.append("conceal")
        visible = false
    }

    func hide() {
        events.append("hide")
        visible = false
        isKey = false
    }

    /// Wispr's paste lands wherever keyboard focus is.
    func paste(_ s: String) {
        if isKey { text += s } else { strays.append(s) }
    }
}

@MainActor
final class FakeWispr: WisprLink {
    var isRunning = true
    var calls: [String] = []
    var pastes: [String] = ["open safari"]
    var pasteDelay: Duration? = .milliseconds(80)
    let panel: FakePanel
    let clock: VirtualClock

    init(panel: FakePanel, clock: VirtualClock) { (self.panel, self.clock) = (panel, clock) }

    func startHandsFree() { calls.append("start") }

    func stopHandsFree() {
        calls.append(panel.isKey ? "stop into panel" : "stop elsewhere")
        guard let pasteDelay else { return }
        let pieces = pastes
        Task { @MainActor in
            await clock.sleep(pasteDelay)
            for piece in pieces {
                panel.paste(piece)
                await clock.sleep(.milliseconds(10))
            }
        }
    }
}

@MainActor
final class FakeFocus: FocusTracker {
    var frontPID: Int32? = 42
    var restored: [Int32] = []
    /// False once the user clicked into another app.
    var stardiveActive = true
    func front() -> Int32? { frontPID }
    func restore(_ pid: Int32) { restored.append(pid) }
}

/// Like SpeechCapture: one recognizer, stopped before `stop()` returns, its final text `finishDelay` later. A new hold
/// resolves a stopped one still waiting with what it heard so far; a cancel resolves it to "".
@MainActor
final class FakeApple: Transcriber {
    var transcript = "open safari please"
    var failure: Error?
    var events: [String] = []
    var finishDelay: Duration = .zero
    /// The current hold's mic is open: started, and not stopped or cancelled since.
    private(set) var listening = false
    private var heard = ""
    private var stopping: FakeStop?
    let clock: VirtualClock

    init(clock: VirtualClock) { self.clock = clock }

    func start() throws {
        end(resolving: heard)
        if let failure { throw failure }
        heard = transcript
        listening = true
        events.append("start")
    }

    func stop() -> Task<String, Never> {
        events.append("stop")
        let text = heard
        guard listening else { return Task { text } }
        listening = false
        let stop = FakeStop()
        stopping = stop
        Task { @MainActor [finishDelay] in
            await clock.sleep(finishDelay)
            stop.resolve(text)
        }
        return Task { await stop.text() }
    }

    func cancel() {
        events.append("cancel")
        end(resolving: "")
    }

    private func end(resolving text: String) {
        listening = false
        stopping?.resolve(text)
        stopping = nil
    }
}

@MainActor
final class FakeStop {
    private var result: String?
    private var waiting: CheckedContinuation<String, Never>?

    func resolve(_ text: String) {
        guard result == nil else { return }
        result = text
        waiting?.resume(returning: text)
        waiting = nil
    }

    func text() async -> String {
        if let result { return result }
        return await withCheckedContinuation { waiting = $0 }
    }
}

@Suite(.inOrder) @MainActor
struct PushToTalkTests {
    let clock = VirtualClock()
    let panel: FakePanel
    let wispr: FakeWispr
    let focus = FakeFocus()
    let apple: FakeApple
    var engine = VoiceEngine.auto
    let lines = LogSink()

    init() {
        panel = FakePanel(clock: clock)
        wispr = FakeWispr(panel: panel, clock: clock)
        apple = FakeApple(clock: clock)
    }

    var talk: PushToTalk { talk(pasteDeadline: .milliseconds(300)) }

    func talk(pasteDeadline: Duration, tap: Duration = .zero) -> PushToTalk {
        var timing = PushToTalk.Timing()
        timing.keyWait = .seconds(1)
        timing.focusRetry = .milliseconds(50)
        timing.pasteDeadline = pasteDeadline
        timing.settle = .milliseconds(40)
        timing.restartGrace = .milliseconds(150)
        timing.finishCeiling = .milliseconds(500)
        timing.poll = .milliseconds(5)
        timing.tap = tap
        let engine = engine
        return PushToTalk(wispr: wispr, panel: panel, focus: focus, apple: apple, engine: { engine }, timing: timing,
                          clock: clock.holdClock, log: lines.write)
    }

    /// Key-up, and time until its outcome.
    func end(_ talk: PushToTalk) async throws -> PushToTalk.Outcome { try await clock.run { await talk.end() } }

    func outcome(_ ending: Task<PushToTalk.Outcome, Never>?) async throws -> PushToTalk.Outcome? {
        try await clock.run { await ending?.value }
    }

    func released(_ talk: PushToTalk) async throws { try await clock.run { await talk.released() } }

    /// While the user holds, focus stays in the user's app (right ⌥ + a key must reach it); key-up focuses the panel before Wispr is
    /// stopped, so the paste lands there, then focus goes back to the app the user was in at key-up.
    @Test func wisprPasteIsTheInstructionAndFocusGoesBack() async throws {
        focus.frontPID = 7
        let talk = talk
        #expect(try talk.begin() == .wispr)
        #expect(!talk.holdsFocus)
        #expect(talk.gatesInput)
        #expect(panel.events == ["show Wispr"])
        #expect(wispr.calls == ["start"])
        #expect(apple.events.isEmpty)
        focus.frontPID = 42  // The user moved to another app mid-hold.
        let heard = try await end(talk)
        #expect(panel.events.prefix(3) == ["show Wispr", "conceal", "focus"])
        #expect(heard == .heard(PushToTalk.Heard("open safari", .wispr)))
        #expect(wispr.calls == ["start", "stop into panel"])
        #expect(focus.restored == [42])
        #expect(!talk.holdsFocus)
        #expect(panel.events.last == "hide")
        #expect(!panel.visible)
        #expect(panel.strays.isEmpty)
    }

    @Test func pasteArrivingInPiecesIsSentOnceWhole() async throws {
        wispr.pastes = ["open ", "safari ", "and search"]
        let talk = talk
        try talk.begin()
        #expect(try await end(talk) == .heard(PushToTalk.Heard("open safari and search", .wispr)))
    }

    /// Key-up conceals the pill at once (let go means off). No paste by the deadline: focus goes back, and a Wispr
    /// paste later than that isn't Stardive's any more (it lands wherever the user is).
    @Test func noPasteByTheDeadlineGivesFocusBack() async throws {
        wispr.pasteDelay = .milliseconds(500)
        let talk = talk
        try talk.begin()
        let ending = Task { await talk.end() }
        #expect(try await outcome(ending) == .nothing)
        #expect(!talk.holdsFocus)
        #expect(focus.restored == [42])
        #expect(panel.events.firstIndex(of: "conceal")! < panel.events.lastIndex(of: "hide")!)
        #expect(!talk.gatesInput)
        await clock.advance(by: .milliseconds(300))
        #expect(panel.text.isEmpty)
        #expect(lines.lines.contains { $0.hasPrefix("no Wispr text within") })
    }

    @Test func noPasteHearsNothingThenGivesFocusBack() async throws {
        wispr.pasteDelay = nil
        let talk = talk
        try talk.begin()
        #expect(try await end(talk) == .nothing)
        #expect(!panel.visible)
        #expect(focus.restored == [42])
        #expect(!talk.holdsFocus)
    }

    /// The user clicked into another app while Stardive held focus: the user isn't pulled back to the earlier one.
    @Test func focusStaysWhereHePutIt() async throws {
        wispr.pasteDelay = nil
        let talk = talk
        try talk.begin()
        focus.stardiveActive = false
        _ = try await end(talk)
        #expect(focus.restored.isEmpty)
        #expect(!talk.holdsFocus)
        #expect(!panel.visible)
        #expect(lines.lines.contains { $0.hasPrefix("focus left where the user put it") })
    }

    @Test func nothingFromEitherIsNothing() async throws {
        wispr.pasteDelay = nil
        apple.transcript = ""
        let talk = talk
        try talk.begin()
        #expect(try await end(talk) == .nothing)
        #expect(!panel.visible)
    }

    @Test func wisprNotRunningUsesAppleWithoutTakingFocus() async throws {
        wispr.isRunning = false
        let talk = talk
        #expect(try talk.begin() == .apple)
        #expect(!talk.holdsFocus)
        #expect(try await end(talk) == .heard(PushToTalk.Heard("open safari please", .apple)))
        #expect(wispr.calls.isEmpty)
        #expect(panel.events == ["show Apple", "conceal", "hide"])
        #expect(focus.restored.isEmpty)
        #expect(lines.lines.contains("listening with Apple: Wispr Flow isn't running"))
    }

    /// Another app's call (Discord) no longer matters for a hold: Wispr runs whenever it can.
    @Test func wisprIsUsedWheneverItRuns() throws {
        #expect(try talk.begin() == .wispr)
        #expect(lines.lines.contains("listening with Wispr: Wispr Flow is running"))
    }

    @Test func configChoosesTheEngine() throws {
        var forcedApple = PushToTalkTests()
        forcedApple.engine = .apple
        #expect(try forcedApple.talk.begin() == .apple)
        #expect(forcedApple.wispr.calls.isEmpty)
        #expect(!forcedApple.panel.events.contains("focus"))
        var forcedWispr = PushToTalkTests()
        forcedWispr.engine = .wispr
        #expect(try forcedWispr.talk.begin() == .wispr)
    }

    @Test func stopWaitsForThePanelToBeKey() async throws {
        panel.keyDelay = .milliseconds(120)
        let talk = talk
        try talk.begin()
        #expect(try await end(talk).heard?.listener == .wispr)
        #expect(wispr.calls == ["start", "stop into panel"])
    }

    /// The panel never became key: Wispr is not stopped into the user's app. It keeps listening, and the user's next hold continues
    /// it, so those words come with the next hold's.
    @Test func panelNeverKeyLeavesWisprListeningForTheNextHold() async throws {
        panel.keyDelay = nil
        let talk = talk
        try talk.begin()
        #expect(try await end(talk) == .nothing)
        #expect(panel.events.filter { $0 == "focus" }.count >= 3)
        #expect(wispr.calls == ["start"])
        #expect(!panel.visible)
        #expect(!talk.holdsFocus)
        #expect(focus.restored == [42])
        #expect(lines.lines.contains { $0.hasPrefix("capture panel never became key") })
        panel.keyDelay = .zero
        wispr.pastes = ["open safari and search for cats"]
        try talk.begin()
        #expect(wispr.calls == ["start", "start"])
        #expect(try await end(talk) == .heard(PushToTalk.Heard("open safari and search for cats", .wispr)))
        #expect(wispr.calls == ["start", "start", "stop into panel"])
        #expect(panel.strays.isEmpty)
    }

    /// A cancel whose panel never became key doesn't stop Wispr into the user's app either.
    @Test func cancelWithThePanelNeverKeyLeavesWisprListening() async throws {
        panel.keyDelay = nil
        let talk = talk
        try talk.begin()
        talk.cancel()
        try await released(talk)
        #expect(wispr.calls == ["start"])
        #expect(!talk.holdsFocus)
        #expect(focus.restored == [42])
        #expect(panel.strays.isEmpty)
    }

    @Test func cancelStopsWisprIntoThePanelAndSendsNothing() async throws {
        let talk = talk
        try talk.begin()
        talk.cancel()
        #expect(apple.events == ["cancel"])
        #expect(!panel.visible)
        try await released(talk)
        #expect(wispr.calls == ["start", "stop into panel"])
        #expect(focus.restored == [42])
        #expect(panel.strays.isEmpty)
        #expect(try await end(talk) == .dropped)
    }

    /// Pressing again while the last hold still waits for Wispr: Stardive is frontmost then, and the app the user came from
    /// is still the one to go back to.
    @Test func holdingAgainWhileFinishingKeepsTheOriginalApp() async throws {
        wispr.pasteDelay = nil
        let talk = talk
        try talk.begin()
        let first = Task { await talk.end() }
        await clock.advance(by: .milliseconds(50))
        focus.frontPID = 7
        wispr.pasteDelay = .milliseconds(50)
        try talk.begin()
        #expect(panel.visible)
        await clock.advance(by: .milliseconds(150))  // Past restartGrace, so Wispr started for this hold.
        #expect(try await end(talk).heard?.listener == .wispr)
        _ = try await outcome(first)
        #expect(focus.restored == [42])
    }

    @Test func inputStaysGatedUntilTheWordsAreInOnEitherPath() async throws {
        wispr.isRunning = false
        apple.finishDelay = .milliseconds(150)
        let talk = talk
        #expect(!talk.gatesInput)
        try talk.begin()
        #expect(talk.gatesInput)
        let ending = Task { await talk.end() }
        await clock.advance(by: .milliseconds(60))
        #expect(talk.gatesInput)
        _ = try await outcome(ending)
        #expect(!talk.gatesInput)

        wispr.isRunning = true
        wispr.pasteDelay = nil
        try talk.begin()
        let wisprEnding = Task { await talk.end() }
        await clock.advance(by: .milliseconds(60))
        #expect(talk.gatesInput)
        _ = try await outcome(wisprEnding)
        #expect(!talk.gatesInput)
    }

    @Test func appleFailingToStartHidesThePill() {
        wispr.isRunning = false
        apple.failure = DesktopError("no mic")
        let talk = talk
        #expect(throws: DesktopError.self) { try talk.begin() }
        #expect(panel.events == ["show Apple", "hide"])
        #expect(!panel.visible)
        #expect(talk.listener == nil)
    }

    /// The recognizer never answers: the pill still goes at the ceiling, and the user hears "Didn't catch that".
    @Test func aHungRecognizerCantKeepThePillUp() async throws {
        wispr.isRunning = false
        apple.finishDelay = .seconds(30)
        let talk = talk
        try talk.begin()
        let started = clock.now
        #expect(try await end(talk) == .nothing)
        #expect(clock.now - started < .seconds(2))
        #expect(!panel.visible)
        #expect(lines.lines.contains { $0.hasPrefix("no transcript within") })
    }

    /// Holding again while the last hold is still finishing: the new hold owns the pill; the old one hands off
    /// nothing itself and doesn't hide the new pill. Its words lead the new hold's, in one message, and its own key-up
    /// resolves `.dropped` once the new hold's key-up has taken them.
    @Test func aNewHoldWhileTheLastIsFinishingSendsBothAsOneMessage() async throws {
        wispr.isRunning = false
        apple.finishDelay = .milliseconds(200)
        let talk = talk
        try talk.begin()
        let first = Task { await talk.end() }
        await clock.advance(by: .milliseconds(30))
        apple.transcript = "and search for cats"
        try talk.begin()
        #expect(panel.visible)
        #expect(talk.listener == .apple)
        #expect(try await end(talk) == .heard(PushToTalk.Heard("open safari please and search for cats", .apple)))
        #expect(try await outcome(first) == .dropped)
        #expect(!panel.visible)
        #expect(talk.listener == nil)
        #expect(!talk.gatesInput)
    }

    /// Pressed again right after key-up (no gap), or while the last hold's transcript is still coming: the last hold's
    /// stop can't reach the new hold's recognizer, and what the last hold heard leads the new hold's words.
    @Test(arguments: [0, 30])
    func aRepressKeepsTheNewHoldListeningAndTheLastHoldsWords(gapMilliseconds: Int) async throws {
        wispr.isRunning = false
        apple.finishDelay = .milliseconds(200)
        let talk = talk
        try talk.begin()
        let first = talk.keyUp()
        if gapMilliseconds > 0 { await clock.advance(by: .milliseconds(gapMilliseconds)) }
        apple.transcript = "and search for cats"
        try talk.begin()
        await clock.advance(by: .milliseconds(30))
        #expect(apple.listening)
        #expect(apple.events == ["start", "stop", "start"])
        #expect(try await end(talk) == .heard(PushToTalk.Heard("open safari please and search for cats", .apple)))
        #expect(try await outcome(first) == .dropped)
    }

    /// Wispr had pasted (still settling) when the user pressed again: that text leads the new hold's paste.
    @Test func aPastedHoldStillSettlingLeadsTheNextHold() async throws {
        let talk = talk
        try talk.begin()
        let first = Task { await talk.end() }
        #expect(await clock.until { !panel.text.isEmpty })
        wispr.pastes = ["search for cats"]
        try talk.begin()
        #expect(try await end(talk) == .heard(PushToTalk.Heard("open safari search for cats", .wispr)))
        #expect(try await outcome(first) == .dropped)
        #expect(focus.restored == [42])
    }

    /// Wispr was stopped but hadn't pasted when the user pressed again: a start right after a stop loses what Wispr is
    /// still transcribing, so the new hold holds back start-hands-free until that paste lands. It is the first hold's
    /// text, once, ahead of the new hold's: not the Apple fallback as well.
    @Test func aRepressWaitsForTheLastHoldsPasteBeforeRestartingWispr() async throws {
        wispr.pasteDelay = .milliseconds(100)
        let talk = talk
        try talk.begin()
        let first = Task { await talk.end() }
        await clock.advance(by: .milliseconds(40))
        #expect(wispr.calls == ["start", "stop into panel"])
        wispr.pastes = ["search for cats"]
        wispr.pasteDelay = .milliseconds(20)
        try talk.begin()
        #expect(wispr.calls == ["start", "stop into panel"])
        await clock.advance(by: .milliseconds(150))
        #expect(wispr.calls == ["start", "stop into panel", "start"])
        #expect(lines.lines.contains("an earlier hold's paste landed before Wispr restarted"))
        #expect(panel.text.isEmpty)
        #expect(try await end(talk) == .heard(PushToTalk.Heard("open safari search for cats", .wispr)))
        #expect(try await outcome(first) == .dropped)
        #expect(panel.strays.isEmpty)
    }

    /// The last hold's paste is slower than restartGrace: Wispr starts at the grace, and that paste lands only after
    /// the new hold's stop. Wispr pastes in stop order, so the first paste is the last hold's and the next is this one's.
    @Test func anOwedPasteAfterTheNextStopIsNotTakenForTheNextHolds() async throws {
        wispr.pasteDelay = .milliseconds(400)
        let talk = talk(pasteDeadline: .seconds(1))
        try talk.begin()
        let first = Task { await talk.end() }
        await clock.advance(by: .milliseconds(40))
        wispr.pastes = ["search for cats"]
        // Lands after the last hold's paste however late this hold's stop comes: Wispr pastes in stop order.
        wispr.pasteDelay = .milliseconds(350)
        try talk.begin()
        #expect(await clock.until { wispr.calls.count == 3 })
        #expect(wispr.calls == ["start", "stop into panel", "start"])
        #expect(panel.text.isEmpty)
        let started = clock.now
        #expect(try await end(talk) == .heard(PushToTalk.Heard("open safari search for cats", .wispr)))
        #expect(clock.now - started < .milliseconds(700))  // Its own paste (~400 ms), not the 1 s deadline.
        #expect(try await outcome(first) == .dropped)
        #expect(panel.strays.isEmpty)
    }

    /// Let go while the new hold still waited to start Wispr: no stray start or stop, and the last hold's words still
    /// go, once its paste lands.
    @Test func lettingGoBeforeWisprRestartsSendsTheLastHoldsWordsAlone() async throws {
        wispr.pasteDelay = .milliseconds(100)
        let talk = talk
        try talk.begin()
        let first = Task { await talk.end() }
        await clock.advance(by: .milliseconds(30))
        try talk.begin()
        await clock.advance(by: .milliseconds(30))
        #expect(try await end(talk) == .heard(PushToTalk.Heard("open safari", .wispr)))
        #expect(try await outcome(first) == .dropped)
        #expect(wispr.calls == ["start", "stop into panel"])
        #expect(focus.restored == [42])
        #expect(!talk.holdsFocus)
        #expect(!talk.gatesInput)
        #expect(lines.lines.contains("let go before Wispr started"))
    }

    /// Key-up lets go of the hold before anything is awaited, so a press straight after it is a new hold (taking the
    /// last one's words), never a repeat of the one still held.
    @Test func aPressRightAfterKeyUpIsANewHold() async throws {
        let talk = talk
        try talk.begin()
        let first = talk.keyUp()
        #expect(talk.listener == nil)
        #expect(talk.gatesInput)
        try talk.begin()
        #expect(talk.listener == .wispr)
        #expect(lines.lines.contains("pressed again while the last hold was finishing; its words lead this hold's message"))
        // The first hold's Wispr was never stopped: it kept listening, and the one paste has both holds' words.
        #expect(try await end(talk) == .heard(PushToTalk.Heard("open safari", .wispr)))
        #expect(try await outcome(first) == .dropped)
        #expect(wispr.calls == ["start", "start", "stop into panel"])
    }

    /// A cancelled hold's paste landing while the next hold is still held is the words the user cancelled: it is cleared
    /// from the field as it lands and never leaks into the next hold.
    @Test func aCancelledHoldsLatePasteDuringTheNextHoldIsDiscarded() async throws {
        wispr.pasteDelay = .milliseconds(400)
        let talk = talk(pasteDeadline: .seconds(1))
        try talk.begin()
        talk.cancel()
        await clock.advance(by: .milliseconds(30))
        #expect(wispr.calls == ["start", "stop into panel"])
        wispr.pastes = ["search for cats"]
        wispr.pasteDelay = .milliseconds(100)
        try talk.begin()
        #expect(await clock.until { wispr.calls.count == 3 })
        #expect(wispr.calls == ["start", "stop into panel", "start"])
        #expect(await clock.until(within: .seconds(1)) { lines.lines.contains("discarded a cancelled hold's paste that landed during this hold") })
        #expect(panel.text.isEmpty)
        #expect(try await end(talk) == .heard(PushToTalk.Heard("search for cats", .wispr)))
        #expect(panel.strays.isEmpty)
    }

    /// Pressed again within restartGrace of a cancel: Wispr waits for the cancelled hold's paste, which is thrown away
    /// as it lands, then starts for the new hold.
    @Test func aCancelledHoldsPasteDuringTheRestartGraceIsDiscarded() async throws {
        wispr.pasteDelay = .milliseconds(80)
        let talk = talk
        try talk.begin()
        talk.cancel()
        await clock.advance(by: .milliseconds(20))
        #expect(wispr.calls == ["start", "stop into panel"])
        wispr.pastes = ["search for cats"]
        wispr.pasteDelay = .milliseconds(30)
        try talk.begin()
        #expect(wispr.calls == ["start", "stop into panel"])
        await clock.advance(by: .milliseconds(140))
        #expect(wispr.calls == ["start", "stop into panel", "start"])
        #expect(lines.lines.contains("an earlier hold's paste landed before Wispr restarted"))
        #expect(panel.text.isEmpty)
        #expect(try await end(talk) == .heard(PushToTalk.Heard("search for cats", .wispr)))
        #expect(panel.strays.isEmpty)
    }

    /// A cancelled hold that heard nothing never pastes. A new hold started past restartGrace but within the cancelled
    /// hold's paste deadline (as at 1 s after a real cancel) gets its own paste, even though it lands inside that deadline.
    @Test func aSilentCancelledHoldDoesNotSwallowTheNextHoldsWords() async throws {
        wispr.pasteDelay = nil
        let talk = talk
        try talk.begin()
        talk.cancel()
        await clock.advance(by: .milliseconds(30))
        #expect(wispr.calls == ["start", "stop into panel"])
        // Past restartGrace (counted from the stop, up to 30 ms after the cancel), within the cancelled hold's paste deadline.
        await clock.advance(by: .milliseconds(190))
        wispr.pastes = ["search for cats"]
        wispr.pasteDelay = .milliseconds(30)
        try talk.begin()
        #expect(wispr.calls == ["start", "stop into panel", "start"])
        await clock.advance(by: .milliseconds(30))
        let started = clock.now
        #expect(try await end(talk) == .heard(PushToTalk.Heard("search for cats", .wispr)))
        #expect(clock.now - started < .milliseconds(290))  // Its own paste, not the deadline.
        #expect(lines.lines.contains("a cancelled hold's paste never landed; what lands after this hold's stop is this hold's"))
        #expect(panel.strays.isEmpty)
    }

    /// The same once key-up had already stopped Wispr: a cancel while it finishes still owes the paste to no one.
    @Test func aCancelWhileFinishingKeepsItsLatePasteOutOfTheNextHold() async throws {
        wispr.pasteDelay = .milliseconds(250)
        let talk = talk
        try talk.begin()
        let first = Task { await talk.end() }
        await clock.advance(by: .milliseconds(20))
        #expect(wispr.calls == ["start", "stop into panel"])
        talk.cancel()
        #expect(try await outcome(first) == .dropped)
        wispr.pastes = ["search for cats"]
        wispr.pasteDelay = .milliseconds(100)
        try talk.begin()
        await clock.advance(by: .milliseconds(300))
        #expect(panel.text.isEmpty)
        #expect(try await end(talk) == .heard(PushToTalk.Heard("search for cats", .wispr)))
        #expect(panel.strays.isEmpty)
    }

    /// Right ⌥ + a key mid-hold: Wispr stops where the user is, the pill goes, and focus never leaves the user's app.
    @Test func abandonStopsWisprWithoutTakingFocus() async throws {
        let talk = talk
        try talk.begin()
        let started = clock.now
        talk.abandon()
        #expect(wispr.calls == ["start", "stop elsewhere"])
        #expect(!panel.visible)
        #expect(!panel.events.contains("focus"))
        #expect(talk.listener == nil)
        #expect(!talk.holdsFocus)
        #expect(!talk.gatesInput)
        try await released(talk)
        #expect(try await end(talk) == .dropped)
        #expect(clock.now - started < .milliseconds(100))
        #expect(focus.restored.isEmpty)
        talk.abandon()
        #expect(wispr.calls == ["start", "stop elsewhere"])
    }

    @Test func abandonOnAppleCancelsTheRecognizer() async throws {
        wispr.isRunning = false
        let talk = talk
        try talk.begin()
        talk.abandon()
        #expect(apple.events == ["start", "cancel"])
        #expect(!apple.listening)
        #expect(panel.events == ["show Apple", "hide"])
        #expect(!talk.gatesInput)
        #expect(try await end(talk) == .dropped)
    }

    /// Pressed again right after a chord: whatever the abandoned Wispr pastes isn't taken for this hold's words.
    /// Its start waits out `restartGrace`, which (as with real Wispr: 600 ms against ~450 ms) outlasts the abandoned
    /// paste, so that paste lands in the user's app, never in this hold's session or panel.
    @Test func aHoldRightAfterAnAbandonGetsOnlyItsOwnWords() async throws {
        wispr.pasteDelay = .milliseconds(60)
        wispr.pastes = ["ignored"]
        let talk = talk
        try talk.begin()
        talk.abandon()
        wispr.pastes = ["search for cats"]
        try talk.begin()
        #expect(wispr.calls == ["start", "stop elsewhere"])
        #expect(await clock.until { wispr.calls.count == 3 })
        // The abandoned paste lands before this hold lets go.
        #expect(await clock.until { panel.strays == ["ignored"] })
        #expect(try await end(talk) == .heard(PushToTalk.Heard("search for cats", .wispr)))
        #expect(panel.strays == ["ignored"])
        #expect(!talk.holdsFocus)
    }

    /// The panel was key for an earlier hold's paste when a quick re-press turned out to be a shortcut: the earlier
    /// hold's words still land in the panel and are sent, and only then does focus go back.
    @Test func abandonWhileAnEarlierHoldsPasteIsOwedStillSendsItsWords() async throws {
        wispr.pasteDelay = .milliseconds(400)
        let talk = talk(pasteDeadline: .seconds(1))
        try talk.begin()
        let first = Task { await talk.end() }
        #expect(await clock.until { talk.holdsFocus && panel.isKey && wispr.calls.count == 2 })
        try talk.begin()
        talk.abandon()
        #expect(!panel.visible)
        #expect(talk.holdsFocus)
        #expect(talk.gatesInput)
        #expect(try await outcome(first) == .heard(PushToTalk.Heard("open safari", .wispr)))
        #expect(wispr.calls == ["start", "stop into panel"])
        #expect(panel.strays.isEmpty)
        #expect(!talk.holdsFocus)
        #expect(focus.restored == [42])
        #expect(!talk.gatesInput)
    }

    /// The re-press's Wispr had started (the earlier paste was in) when it turned out to be a shortcut: the earlier
    /// hold's words are sent, and the abandoned hold's paste is swallowed by the panel before focus goes back.
    @Test func abandonAfterTheRepressStartedWisprSendsTheEarlierWordsAndSwallowsItsOwn() async throws {
        wispr.pasteDelay = .milliseconds(60)
        let talk = talk(pasteDeadline: .seconds(1))
        try talk.begin()
        let first = Task { await talk.end() }
        #expect(await clock.until { talk.holdsFocus && panel.isKey && wispr.calls.count == 2 })
        try talk.begin()
        #expect(await clock.until { wispr.calls.count == 3 })
        wispr.pastes = ["shortcut noise"]
        talk.abandon()
        #expect(try await outcome(first) == .heard(PushToTalk.Heard("open safari", .wispr)))
        try await released(talk)
        #expect(wispr.calls == ["start", "stop into panel", "start", "stop into panel"])
        #expect(panel.strays.isEmpty)
        #expect(panel.text.isEmpty)
        #expect(!talk.holdsFocus)
        #expect(focus.restored == [42])
        #expect(!talk.gatesInput)
    }

    /// Stop while a Wispr hold is held (focus still in the user's app): the panel takes focus so the cancelled words land there.
    @Test func cancelWhileHeldTakesFocusToSwallowThePaste() async throws {
        let talk = talk
        try talk.begin()
        #expect(!talk.holdsFocus)
        talk.cancel()
        #expect(talk.holdsFocus)
        try await released(talk)
        #expect(wispr.calls == ["start", "stop into panel"])
        #expect(panel.strays.isEmpty)
        #expect(focus.restored == [42])
        #expect(!talk.holdsFocus)
    }

    /// A stray tap of the talk key: nothing to wait for, nothing to say, and focus never leaves the user's app.
    @Test func aTapEndsAtOnceWithoutAWord() async throws {
        focus.frontPID = 7
        let talk = talk(pasteDeadline: .seconds(3), tap: .milliseconds(350))
        try talk.begin()
        let start = clock.now
        #expect(try await end(talk) == .dropped)
        #expect(clock.now - start < .seconds(1))
        #expect(wispr.calls == ["start", "stop elsewhere"])
        #expect(!panel.events.contains("focus"))
        #expect(!talk.gatesInput)
    }

    /// The key bounced (the user's log, 2026-12-22): let go, then down and up again before Wispr was stopped. Wispr still holds the
    /// first hold's words, so the second press is no stray tap: its stop must go into the panel, and the words are sent.
    @Test func aTapRightAfterAHoldKeepsThatHoldsWords() async throws {
        panel.keyDelay = .milliseconds(100)
        wispr.pastes = ["real words"]
        let talk = talk(pasteDeadline: .milliseconds(300), tap: .milliseconds(60))
        try talk.begin()
        await clock.advance(by: .milliseconds(80))
        let first = Task { await talk.end() }
        await clock.advance(by: .milliseconds(10))
        try talk.begin()
        let second = try await end(talk)
        #expect([try await outcome(first), second].compactMap { $0?.heard?.text } == ["real words"])
        #expect(panel.strays.isEmpty)
    }

    /// Stray taps while a real hold's paste is still on its way: each supersedes the last, and the user's words are still sent, once.
    @Test(arguments: [1, 2, 3]) func tapsWhileAPasteIsOwedKeepTheWords(_ taps: Int) async throws {
        wispr.pastes = ["real words"]
        wispr.pasteDelay = .milliseconds(250)
        let talk = talk(pasteDeadline: .seconds(1), tap: .milliseconds(60))
        try talk.begin()
        await clock.advance(by: .milliseconds(80))
        var outcomes = [Task { await talk.end() }]
        #expect(await clock.until { wispr.calls.last == "stop into panel" })
        wispr.pastes = []
        for _ in 0..<taps {
            try talk.begin()
            await clock.advance(by: .milliseconds(10))
            outcomes.append(Task { await talk.end() })
            await clock.advance(by: .milliseconds(30))
        }
        var heard: [String] = []
        for ending in outcomes { if let text = try await outcome(ending)?.heard?.text { heard.append(text) } }
        #expect(heard == ["real words"])
        #expect(panel.strays.isEmpty)
    }

    /// Wispr was left listening because the panel never took focus; a stray tap later must not paste that into the user's app.
    @Test func aTapOverAStrandedHoldKeepsItsWords() async throws {
        panel.keyDelay = nil
        wispr.pastes = ["real words"]
        let talk = talk(pasteDeadline: .milliseconds(300), tap: .milliseconds(60))
        try talk.begin()
        await clock.advance(by: .milliseconds(80))
        #expect(try await end(talk) == .nothing)
        panel.keyDelay = .zero
        try talk.begin()
        #expect(try await end(talk) == .heard(PushToTalk.Heard("real words", .wispr)))
        #expect(panel.strays.isEmpty)
    }

    @Test func aHoldLongerThanATapIsHeard() async throws {
        let talk = talk(pasteDeadline: .milliseconds(300), tap: .milliseconds(20))
        try talk.begin()
        await clock.advance(by: .milliseconds(40))
        #expect(try await end(talk) == .heard(PushToTalk.Heard("open safari", .wispr)))
    }

    @Test func defaultTimingSettlesFastButWaitsForSlowWispr() {
        let timing = PushToTalk.Timing()
        #expect(timing.settle == .milliseconds(100))
        #expect(timing.pasteDeadline == .seconds(3))
        #expect(timing.restartGrace == .milliseconds(600))
        #expect(timing.keyWait == .seconds(1))
        #expect(timing.tap == .milliseconds(350))
    }

    /// The first hold's Wispr was never stopped (its panel wasn't key yet), so Wispr kept listening through the new
    /// hold and pastes both in one go: the first hold adds nothing of its own, or its words would come twice.
    @Test func wisprStillListeningCarriesTheFirstHoldItself() async throws {
        panel.keyDelay = .milliseconds(100)
        let talk = talk
        try talk.begin()
        let first = Task { await talk.end() }
        await clock.advance(by: .milliseconds(30))
        #expect(wispr.calls == ["start"])
        wispr.pastes = ["open safari and search for cats"]
        try talk.begin()
        #expect(try await end(talk) == .heard(PushToTalk.Heard("open safari and search for cats", .wispr)))
        #expect(try await outcome(first) == .dropped)
    }

    /// A press that fails to start doesn't leave the first hold's words waiting to lead some later message.
    @Test func aHoldThatFailsToStartDropsCarriedWords() async throws {
        wispr.isRunning = false
        apple.finishDelay = .milliseconds(200)
        let talk = talk
        try talk.begin()
        let first = Task { await talk.end() }
        await clock.advance(by: .milliseconds(30))
        apple.failure = DesktopError("no mic")
        #expect(throws: DesktopError.self) { try talk.begin() }
        apple.failure = nil
        _ = try await outcome(first)
        apple.transcript = "and search for cats"
        apple.finishDelay = .zero
        try talk.begin()
        #expect(try await end(talk) == .heard(PushToTalk.Heard("and search for cats", .apple)))
    }

    /// A cancel drops what earlier holds carried as well.
    @Test func cancelDropsCarriedWords() async throws {
        wispr.isRunning = false
        apple.finishDelay = .milliseconds(200)
        let talk = talk
        try talk.begin()
        let first = Task { await talk.end() }
        await clock.advance(by: .milliseconds(30))
        try talk.begin()
        talk.cancel()
        #expect(try await outcome(first) == .dropped)
        apple.transcript = "and search for cats"
        apple.finishDelay = .zero
        try talk.begin()
        #expect(try await end(talk) == .heard(PushToTalk.Heard("and search for cats", .apple)))
    }

    /// Stop or Esc Esc after key-up, while the words are still coming: nothing is sent and the pill goes at once.
    @Test func cancelWhileFinishingDropsTheHold() async throws {
        wispr.isRunning = false
        apple.finishDelay = .milliseconds(200)
        let talk = talk
        try talk.begin()
        let ending = Task { await talk.end() }
        await clock.advance(by: .milliseconds(30))
        talk.cancel()
        #expect(!panel.visible)
        #expect(try await outcome(ending) == .dropped)
        #expect(!talk.gatesInput)
    }

    /// Stop or Esc Esc again while a cancelled Wispr hold still waits to swallow its paste: focus goes back at once.
    @Test func cancelAgainEndsTheSwallowAndGivesFocusBack() async throws {
        wispr.pasteDelay = nil
        let talk = talk
        try talk.begin()
        talk.cancel()
        await clock.advance(by: .milliseconds(30))
        #expect(wispr.calls == ["start", "stop into panel"])
        #expect(talk.holdsFocus)
        talk.cancel()
        #expect(!talk.holdsFocus)
        #expect(!talk.gatesInput)
        #expect(focus.restored == [42])
        try await released(talk)
        #expect(focus.restored == [42])
    }

    /// The panel never became key, so Wispr is still listening: the second cancel stops it, then gives focus back.
    @Test func cancelAgainBeforeWisprWasStoppedStillStopsIt() async throws {
        panel.keyDelay = nil
        let talk = talk
        try talk.begin()
        talk.cancel()
        talk.cancel()
        #expect(wispr.calls == ["start", "stop elsewhere"])
        #expect(focus.restored == [42])
        #expect(!talk.holdsFocus)
        try await released(talk)
        #expect(wispr.calls == ["start", "stop elsewhere"])
    }

    @Test func cancelWhileWisprIsFinishingHidesThePillAndSwallowsItsPaste() async throws {
        wispr.pasteDelay = .milliseconds(150)
        let talk = talk
        try talk.begin()
        let ending = Task { await talk.end() }
        await clock.advance(by: .milliseconds(60))
        talk.cancel()
        #expect(!panel.visible)
        #expect(try await outcome(ending) == .dropped)
        try await released(talk)
        #expect(!talk.holdsFocus)
        #expect(focus.restored == [42])
        #expect(panel.strays.isEmpty)
        #expect(wispr.calls == ["start", "stop into panel"])
    }
}

struct CallDetectorTests {
    let stardive: Int32 = 7

    func user(_ bundleID: String, input: Bool, output: Bool = false, pid: Int32 = 100) -> AudioUser {
        AudioUser(pid: pid, bundleID: bundleID, name: bundleID, input: input, output: output)
    }

    @Test func anotherAppOnTheMicIsACall() {
        #expect(CallDetector.call(among: [user("com.google.Chrome.helper", input: true)], stardivePID: stardive) != nil)
        #expect(CallDetector.call(among: [user("us.zoom.xos", input: true)], stardivePID: stardive) != nil)
        #expect(CallDetector.call(among: [user("", input: true)], stardivePID: stardive) != nil)
    }

    /// Discord playing a notification, a stream or a video isn't a call; holding the mic is.
    @Test func playingAudioAloneIsNotACall() {
        #expect(CallDetector.call(among: [user("com.hnc.Discord", input: false, output: true)], stardivePID: stardive) == nil)
        #expect(CallDetector.call(among: [user("com.apple.avconferenced", input: false, output: true)], stardivePID: stardive) == nil)
        #expect(CallDetector.call(among: [user("com.google.Chrome.helper", input: false, output: true)], stardivePID: stardive) == nil)
        #expect(CallDetector.call(among: [user("com.hnc.Discord", input: true, output: true)], stardivePID: stardive)?.bundleID == "com.hnc.Discord")
    }

    @Test func stardiveWisprAndSystemListenersAreIgnored() {
        let quiet = [
            user("dev.stardive.app", input: true, pid: stardive),
            user("com.electron.wispr-flow.helper", input: true),
            user("com.electron.wispr-flow.accessibility-mac-app", input: true),
            user("com.apple.replayd", input: true),
            user("com.apple.CoreSpeech", input: true),
            user("com.apple.Siri", input: true),
            user("app.zen-browser.zen", input: false, output: true),
            user("com.hnc.Discord", input: false, output: false),
        ]
        #expect(CallDetector.call(among: quiet, stardivePID: stardive) == nil)
        #expect(CallDetector.call(among: [], stardivePID: stardive) == nil)
    }

    @Test func choiceFollowsConfigAndWispr() {
        #expect(VoiceChoice.choose(.auto, wisprRunning: true).listener == .wispr)
        #expect(VoiceChoice.choose(.auto, wisprRunning: false).listener == .apple)
        #expect(VoiceChoice.choose(.wispr, wisprRunning: true).listener == .wispr)
        #expect(VoiceChoice.choose(.wispr, wisprRunning: false).listener == .apple)
        #expect(VoiceChoice.choose(.apple, wisprRunning: true).listener == .apple)
    }

    @Test func configParses() {
        #expect(StardiveConfig(parsing: "voice_engine = apple").voiceEngine == .apple)
        #expect(StardiveConfig(parsing: "# hi\nvoice_engine = \"Wispr\"  # forced\n").voiceEngine == .wispr)
        #expect(StardiveConfig(parsing: "voice_engine = banana").voiceEngine == .auto)
        #expect(StardiveConfig(parsing: "").voiceEngine == .auto)
        #expect(StardiveConfig.load(URL(fileURLWithPath: "/nonexistent/stardive.toml")) == StardiveConfig())
    }
}
