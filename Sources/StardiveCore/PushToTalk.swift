import Foundation

/// Wispr Flow, driven only through its public hands-free links.
@MainActor
public protocol WisprLink {
    var isRunning: Bool { get }
    func startHandsFree()
    func stopHandsFree()
}

/// The listening pill. For Wispr it also holds the text field Wispr pastes into; for Apple it never takes focus.
@MainActor
public protocol CapturePanel: AnyObject {
    /// On screen, not key.
    func show(_ listener: Listener)
    /// Brings Stardive forward with the field focused (Wispr only).
    func focus()
    var isKey: Bool { get }
    var text: String { get }
    func clearText()
    /// Off screen to the eye but still focused, so Wispr's paste after a cancel lands here and not in the user's app.
    func conceal()
    func hide()
}

@MainActor
public protocol FocusTracker {
    func front() -> Int32?
    /// Stardive is still the active app: the user hasn't clicked into another one meanwhile.
    var stardiveActive: Bool { get }
    func restore(_ pid: Int32)
}

/// Apple's on-device recognizer for one hold.
@MainActor
public protocol Transcriber: AnyObject {
    /// Starts a hold. A stopped hold still resolving resolves now with what it heard so far.
    func start() throws
    /// Stops listening before it returns, so a `start()` right after belongs to the next hold; the task resolves to this
    /// hold's transcript.
    func stop() -> Task<String, Never>
    /// Stops listening; a stopped hold still resolving resolves to "".
    func cancel()
}

/// What a hold's waits and deadlines go by: the system's clock, or a test's own.
@MainActor
public struct HoldClock {
    var now: @MainActor () -> ContinuousClock.Instant = { .now }
    /// Returns early once its task is cancelled.
    var sleep: @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }

    public nonisolated init() {}
}

/// One push-to-talk hold. Wispr listens while the user's app keeps focus (right ⌥ + a key must still reach it); at key-up
/// Stardive takes focus so Wispr's paste lands in Stardive's panel. Apple's recognizer runs alongside as the fallback.
/// Each hold ends in one outcome, the pill leaves with it, and focus goes back to the app the user was in.
/// A newer hold, or a cancel, supersedes a hold still finishing: that one hands off nothing and leaves the pill alone.
/// A newer hold keeps its words, though: they lead the newer hold's message. A cancel drops them. If the newer hold turns
/// out to be a shortcut (`abandon`), the superseded hold's own key-up resolves to its words after all.
///
/// Wispr transcribes one stop at a time and pastes in stop order, so pastes still owed to earlier holds land in the field
/// before this hold's: each is taken, in order, by the hold it belongs to.
@MainActor
public final class PushToTalk {
    public struct Timing: Sendable {
        /// At key-up, the most to wait for the panel to become key. Wispr is never stopped while the user's app has focus.
        public var keyWait: Duration = .seconds(1)
        /// While waiting for the panel to become key, how often to ask for focus again.
        public var focusRetry: Duration = .milliseconds(150)
        /// After a stop, the most to wait for Wispr's paste, with focus held from the user's app. Of 250 pastes, 248 landed
        /// within 1.5 s; the slowest took 2.3 s. A later one lands wherever the user is.
        public var pasteDeadline: Duration = .milliseconds(1500)
        /// How long the field must stay unchanged after a paste lands before it counts as whole.
        public var settle: Duration = .milliseconds(100)
        /// After stop-hands-free, the most a new hold waits for that paste before starting Wispr again: a start right
        /// after a stop loses words Wispr is still transcribing.
        public var restartGrace: Duration = .milliseconds(600)
        /// The most a hold waits for Apple's transcript after key-up, whatever the recognizer does.
        public var finishCeiling: Duration = .seconds(3)
        public var poll: Duration = .milliseconds(50)
        /// A hold let go sooner is a stray tap: no words, no 1.5 s wait for them. The shortest of 148 holds that had words
        /// lasted 0.68 s; 11 of the 23 that had none lasted at most 0.33 s.
        public var tap: Duration = .milliseconds(350)

        public init() {}
    }

    public struct Heard: Sendable, Equatable {
        public let text: String
        public let listener: Listener

        public init(_ text: String, _ listener: Listener) {
            self.text = text
            self.listener = listener
        }
    }

    public enum Outcome: Sendable, Equatable {
        case heard(Heard)
        /// Neither engine heard words: "Didn't catch that."
        case nothing
        /// Cancelled, superseded by a newer hold, or no hold was running: nothing to say.
        case dropped

        public var heard: Heard? {
            if case .heard(let heard) = self { heard } else { nil }
        }
    }

    private let wispr: WisprLink
    private let panel: CapturePanel
    private let focus: FocusTracker
    private let apple: Transcriber
    private let engine: () -> VoiceEngine
    private let timing: Timing
    private let clock: HoldClock
    private let log: (String) -> Void

    /// The engine of the hold whose key is down.
    public private(set) var listener: Listener?
    /// Stardive's panel has keyboard focus (from key-up, or a cancel, until the paste is in), so Stardive's own input
    /// actions must wait.
    public private(set) var holdsFocus = false
    /// The newest hold; a cancel moves it on too, so anything still finishing for an older one is dropped.
    private var hold = 0
    private var endings = 0
    /// start-hands-free was sent and stop-hands-free not yet.
    private var wisprLive = false
    /// The hold start-hands-free was last sent for.
    private var wisprHold: Int?
    /// When stop-hands-free was last sent.
    private var wisprStopped: ContinuousClock.Instant?
    /// When a cancelled hold's stop-hands-free was sent: its paste (words the user cancelled) may still land in the field
    /// for `pasteDeadline` after it.
    private var cancelledStopAt: ContinuousClock.Instant?
    /// The hold whose key-up is being worked out, for a newer key-down to take its words.
    private var finishing: Finishing?
    /// Words of holds a newer key-down superseded, oldest first, to lead the next message.
    private var carried: [Carried] = []
    /// A hold's Wispr was never stopped because the panel never became key: still listening, its words not yet sent.
    /// The next hold continues that session instead of stopping it into the user's app.
    private var wisprStranded = false
    /// Key-up tasks of holds a newer key-down superseded, by hold: each resolves `.dropped` once a newer hold's key-up
    /// (or a cancel) takes over their words, or to those words if the newer hold is abandoned.
    private var handoffs: [Int: Handoff] = [:]
    /// This hold's start-hands-free, held back until an earlier hold's paste lands or `restartGrace` passes.
    private var starting: Task<Void, Never>?
    /// While this hold's Wispr listens, takes pastes still owed to earlier holds as they land.
    private var owedWatch: Task<Void, Never>?

    private struct Finishing {
        let token: Int
        let listener: Listener
        let apple: Task<String, Never>?
    }

    private struct Carried {
        /// What Wispr pasted for it (trimmed); Apple's transcript stands in when there is none.
        var wispr: String
        /// Wispr was stopped for it at `stopped` and its paste hasn't landed: the next paste owed is this one's.
        var awaitingPaste: Bool
        let stopped: ContinuousClock.Instant?
        /// A cancelled hold's: its paste is taken so it can't pass for a newer hold's words, then thrown away. Only until
        /// the newer hold's own stop: a cancelled hold may have been silent, and then the next paste is the newer one's.
        let cancelled: Bool
        let apple: Task<String, Never>?

        mutating func take(_ text: String) {
            wispr = [wispr, text].filter { !$0.isEmpty }.joined(separator: " ")
            awaitingPaste = false
        }
    }

    /// From key-down until the user's words are in hand (and focus is back), Stardive's own input must wait: a spoken "stop"
    /// can't act before then.
    public var gatesInput: Bool { holdsFocus || listener != nil || endings > 0 }
    private var front: Int32?
    /// When the hold whose key is down began listening.
    private var began = ContinuousClock.now
    /// That hold's Wispr was already listening for an earlier one and still holds its words: however short the hold, its
    /// stop must go into the panel.
    private var continuesWispr = false
    private var appleRunning = false
    private var release: Task<Void, Never>?

    public init(wispr: WisprLink, panel: CapturePanel, focus: FocusTracker, apple: Transcriber,
                engine: @escaping () -> VoiceEngine, timing: Timing = Timing(), clock: HoldClock = HoldClock(),
                log: @escaping (String) -> Void) {
        (self.wispr, self.panel, self.focus, self.apple) = (wispr, panel, focus, apple)
        (self.engine, self.timing, self.clock, self.log) = (engine, timing, clock, log)
    }

    /// Key down.
    @discardableResult
    public func begin() throws -> Listener {
        if let listener { return listener }
        let (chosen, reason) = VoiceChoice.choose(engine(), wisprRunning: wispr.isRunning)
        log("listening with \(chosen.rawValue): \(reason)")
        var superseded: Int?
        if endings > 0, let finishing, finishing.token == hold {
            superseded = finishing.token
            if let words = carry(finishing) { carried.append(words) }
            handoffs[finishing.token] = Handoff()
            log("pressed again while the last hold was finishing; its words lead this hold's message")
        }
        finishing = nil
        hold += 1
        release?.cancel()
        release = nil
        starting?.cancel()
        starting = nil
        if chosen == .apple, holdsFocus { giveBackFocus() }
        continuesWispr = false

        switch chosen {
        case .wispr:
            continuesWispr = wisprLive && (wisprStranded || wisprHold == superseded)
            if wisprLive, wisprStranded {
                log("Wispr is still listening for a hold whose panel never took focus; this hold continues it")
            } else if wisprLive, wisprHold != superseded {
                // A cancelled hold's Wispr is still listening: what it hears was cancelled, so stop it before this
                // hold starts Wispr rather than let both come back as one paste.
                log("stopping the cancelled hold's Wispr first")
                stopWispr()
                cancelledStopAt = wisprStopped
            }
            let cancelledStop = cancelledStopAt
            guardStalePaste()
            panel.show(.wispr)
            panel.clearText()
            // Focus stays in the user's app while the user holds. Only if an earlier hold's paste is still owed does the panel,
            // already key for it, stay key.
            if holdsFocus { panel.focus() }
            if let graceEnd = restartGraceEnd(cancelledStop: cancelledStop) {
                log("Wispr was stopped moments ago and hasn't pasted; starting it once that paste lands")
                let token = hold
                starting = Task { await startWhenPasted(token, graceEnd: graceEnd) }
            } else {
                startWispr()
            }
        case .apple:
            panel.show(.apple)
            do {
                try apple.start()
                appleRunning = true
            } catch {
                panel.hide()
                if !carried.isEmpty { log("hold failed to start; dropping the words it carried") }
                carried = []
                settleHandoffs(.dropped)
                throw error
            }
        }
        listener = chosen
        began = clock.now()
        return chosen
    }

    /// Key up. The hold stops being held before this returns, so a press right after it finds the hold finishing;
    /// the task resolves to what the user said, from Wispr if it pasted in time (an Apple hold: from Apple), after the words
    /// of any hold this one superseded. The pill is gone when it resolves. Nil when no hold was held.
    @discardableResult
    public func keyUp() -> Task<Outcome, Never>? {
        guard let current = listener else { return nil }
        if clock.now() - began < timing.tap, !continuesWispr {
            log("let go at once: a tap, not a hold")
            abandon()
            return Task { .dropped }
        }
        let token = hold
        listener = nil
        panel.conceal()  // Let go means off: the pill goes now, not after Wispr's paste.
        log("key up")
        endings += 1
        let appleText = appleRunning ? apple.stop() : nil
        appleRunning = false
        finishing = Finishing(token: token, listener: current, apple: appleText)
        settleHandoffs(.dropped)
        return Task {
            defer { endings -= 1 }
            let (said, heardBy) = await words(current, appleText, token)
            let earlier = await carriedWords()
            guard token == hold else {
                guard let handoff = handoffs[token] else { return .dropped }
                let outcome = await handoff.outcome()
                handoffs[token] = nil
                return outcome
            }
            carried = []
            finishing = nil
            if holdsFocus { giveBackFocus() } else { panel.hide() }
            let text = [earlier, said].filter { !$0.isEmpty }.joined(separator: " ")
            return text.isEmpty ? .nothing : .heard(Heard(text, heardBy))
        }
    }

    /// Key up, awaiting the outcome.
    public func end() async -> Outcome {
        await keyUp()?.value ?? .dropped
    }

    /// This hold's own words and who heard them; "" once superseded.
    private func words(_ current: Listener, _ appleText: Task<String, Never>?, _ token: Int) async -> (String, Listener) {
        guard current == .wispr else { return (await transcript(appleText), .apple) }
        await starting?.value
        guard token == hold else { return ("", .wispr) }
        guard wisprHold == token else {
            // Let go before Wispr started: it heard nothing of this hold's, and there is nothing to stop.
            log("let go before Wispr started")
            return ("", .wispr)
        }
        guard await stopWisprIntoPanel(token) else {
            guard token == hold else { return ("", .wispr) }
            // Stopping now would paste the user's words into the user's app. Wispr keeps listening; the user's next hold continues it.
            log("capture panel never became key within \(timing.keyWait); left Wispr listening rather than paste into the user's app")
            wisprStranded = true
            giveBackFocus()
            return ("", .wispr)
        }
        if let pasted = await ownPaste(token) { return (pasted, .wispr) }
        guard token == hold else { return ("", .wispr) }
        // The pill and focus go together: a hidden field that keeps focus swallows what the user types and later pulls the user
        // back. A Wispr paste after this isn't ours (it lands wherever the user is).
        log("no Wispr text within \(timing.pasteDeadline)")
        giveBackFocus()
        return ("", .wispr)
    }

    /// What a superseded hold leaves for the next message. Nil when Wispr is still listening for it (the next hold's
    /// paste already has those words) or never started for it (it heard nothing).
    private func carry(_ hold: Finishing) -> Carried? {
        guard hold.listener == .wispr else {
            return Carried(wispr: "", awaitingPaste: false, stopped: nil, cancelled: false, apple: hold.apple)
        }
        guard !wisprLive, wisprHold == hold.token else { return nil }
        let text = pasted
        return Carried(wispr: text, awaitingPaste: text.isEmpty, stopped: wisprStopped, cancelled: false, apple: hold.apple)
    }

    private func carriedWords() async -> String {
        var parts: [String] = []
        for words in carried where !words.cancelled {
            let text = words.wispr.isEmpty ? await transcript(words.apple) : words.wispr
            if !text.isEmpty { parts.append(text) }
        }
        return parts.joined(separator: " ")
    }

    /// A cancelled hold's paste still due when a new hold starts is owed to that cancelled hold, not to this one, if it
    /// lands before this hold's stop.
    private func guardStalePaste() {
        guard let stop = cancelledStopAt else { return }
        cancelledStopAt = nil
        guard clock.now() < stop + timing.pasteDeadline, pasted.isEmpty else { return }  // Already landed: clearing the field drops it.
        log("a cancelled hold's paste may still land; until this hold's stop it won't count as this hold's")
        carried.append(Carried(wispr: "", awaitingPaste: true, stopped: stop, cancelled: true, apple: nil))
    }

    /// When a new Wispr hold must hold back start-hands-free: an earlier hold's stop was just sent and its paste is
    /// still owed, or a cancelled or abandoned hold's stop was (its paste may land anywhere, even in the user's app, and must
    /// not reach this hold's session).
    private func restartGraceEnd(cancelledStop: ContinuousClock.Instant?) -> ContinuousClock.Instant? {
        guard !wisprLive else { return nil }
        let owed = carried.contains(where: \.awaitingPaste) ? wisprStopped : nil
        guard let stopped = [owed, cancelledStop].compactMap({ $0 }).max() else { return nil }
        let end = stopped + timing.restartGrace
        return clock.now() < end ? end : nil
    }

    /// Starts Wispr for `token` once the owed paste lands (taken by its hold) or, while still held, at `graceEnd`.
    /// Let go first: Wispr isn't started, and the owed paste is still waited for, up to its own deadline.
    private func startWhenPasted(_ token: Int, graceEnd: ContinuousClock.Instant) async {
        while pasted.isEmpty {
            guard token == hold, !Task.isCancelled else { return }
            let now = clock.now()
            if listener != nil {
                if now >= graceEnd { break }
            } else if !carried.contains(where: { $0.awaitingPaste && $0.stopped.map { now < $0 + timing.pasteDeadline } == true }) {
                break
            }
            await clock.sleep(timing.poll)
        }
        guard token == hold, !Task.isCancelled else { return }
        if !pasted.isEmpty, let index = carried.firstIndex(where: \.awaitingPaste) {
            guard let landed = await settledPaste(after: 0, until: clock.now(), token) else { return }
            carried[index].take(landed.text)
            panel.clearText()
            log("an earlier hold's paste landed before Wispr restarted")
        }
        guard listener != nil else { return }
        startWispr()
    }

    /// The talk key became part of a shortcut while held (right ⌥ + a key): the hold goes at once and sends nothing of
    /// its own, and focus stays in the user's app. Wispr is stopped where the user is; whatever it pastes in the next `restartGrace`
    /// is not taken for a new hold's words.
    /// If the hold carried an earlier hold's words, those are still sent, through that hold's own key-up task: a panel
    /// that is key for an earlier hold's owed paste stays key until it lands, and this hold's paste is thrown away.
    public func abandon() {
        guard listener != nil else { return }
        hold += 1
        listener = nil
        finishing = nil
        starting?.cancel()
        starting = nil
        if appleRunning { apple.cancel() }
        appleRunning = false
        guard carried.contains(where: { !$0.cancelled }) else {
            carried = []
            settleHandoffs(.dropped)
            if wisprLive {
                stopWispr()
                cancelledStopAt = wisprStopped
            }
            if holdsFocus { giveBackFocus() } else { panel.hide() }
            return
        }
        log("hold abandoned; the words it carried are still sent")
        if wisprLive {
            stopWispr()
            if holdsFocus {
                // Pasted into the panel after the owed pastes: taken in order and thrown away.
                carried.append(Carried(wispr: "", awaitingPaste: true, stopped: wisprStopped, cancelled: true, apple: nil))
            } else {
                cancelledStopAt = wisprStopped
            }
        }
        if holdsFocus { panel.conceal() } else { panel.hide() }
        let token = hold
        let delivery = finishCarried(token)
        for handoff in handoffs.values {
            Task {
                let outcome = await delivery.value
                // Dropped because a newer hold took over: that one now owes these words, and answers for them.
                if outcome != .dropped || token == hold { handoff.resolve(outcome) }
            }
        }
    }

    /// After an abandoned hold that carried earlier holds' words: their owed pastes land and they resolve to those words.
    /// A paste still owed to the abandoned hold keeps the panel key until it is thrown away.
    private func finishCarried(_ token: Int) -> Task<Outcome, Never> {
        endings += 1
        return Task {
            defer { endings -= 1 }
            guard await earlierPastes(token, while: { !$0.cancelled }) != nil else { return .dropped }
            let earlier = await carriedWords()
            guard token == hold else { return .dropped }
            let heardBy: Listener = carried.contains { !$0.cancelled && !$0.wispr.isEmpty } ? .wispr : .apple
            let owedStop = carried.last(where: { $0.cancelled && $0.awaitingPaste })?.stopped
            carried = []
            if let owedStop, holdsFocus {
                panel.clearText()
                cancelledStopAt = owedStop
                release?.cancel()
                release = Task { await discardLatePaste(token) }
            } else if holdsFocus {
                giveBackFocus()
            } else {
                panel.hide()
            }
            return earlier.isEmpty ? .nothing : .heard(Heard(earlier, heardBy))
        }
    }

    private func settleHandoffs(_ outcome: Outcome) {
        for handoff in handoffs.values { handoff.resolve(outcome) }
    }

    /// Stop or Esc Esc while held or still finishing: nothing is sent and the pill goes at once. Again while a cancelled
    /// hold still waits to swallow Wispr's paste: that wait ends and focus goes back now.
    public func cancel() {
        guard listener != nil || endings > 0 || holdsFocus else { return }
        let swallowing = listener == nil && endings == 0
        hold += 1
        listener = nil
        finishing = nil
        carried = []
        settleHandoffs(.dropped)
        starting?.cancel()
        starting = nil
        apple.cancel()
        appleRunning = false
        guard holdsFocus || wisprLive else {
            panel.hide()
            return
        }
        if swallowing {
            release?.cancel()
            release = nil
            if wisprLive {
                // A live Wispr would keep listening; stopping it here may let its paste land in the user's app.
                log("stopping Wispr outside the panel: cancelled again before it was key")
                stopWispr()
            }
            cancelledStopAt = nil
            log("cancelled again; focus goes back now")
            return giveBackFocus()
        }
        panel.conceal()
        // A held Wispr hold hasn't taken focus yet: take it now, so the cancelled words land in the panel.
        if !holdsFocus { takeFocus() }
        let token = hold, stopWispr = wisprLive
        if !stopWispr, pasted.isEmpty, let stopped = wisprStopped, clock.now() < stopped + timing.pasteDeadline {
            cancelledStopAt = stopped
        }
        release?.cancel()
        release = Task {
            if stopWispr {
                guard await stopWisprIntoPanel(token) else {
                    guard token == hold else { return }
                    // Stopping now would paste the cancelled words into the user's app.
                    log("capture panel never became key; left the cancelled hold's Wispr listening")
                    return giveBackFocus()
                }
                if token == hold, !wisprLive { cancelledStopAt = wisprStopped }
            }
            await discardLatePaste(token)
        }
    }

    /// Resolves once focus is back where it was.
    public func released() async {
        await release?.value
    }

    private func startWispr() {
        wispr.startHandsFree()
        wisprLive = true
        wisprStranded = false
        wisprHold = hold
        if carried.contains(where: \.awaitingPaste) {
            let token = hold
            owedWatch = Task { await takeOwedPastes(token) }
        }
    }

    private func stopWispr() {
        owedWatch?.cancel()
        owedWatch = nil
        wispr.stopHandsFree()
        wisprLive = false
        wisprStranded = false
        wisprStopped = clock.now()
    }

    /// Brings the panel forward with the field focused, remembering the app to go back to (unless the panel already holds
    /// focus for an earlier hold, whose app is still the one).
    private func takeFocus() {
        if !holdsFocus { front = focus.front() }
        holdsFocus = true
        panel.focus()
    }

    /// Takes focus and stops Wispr once the panel is key, so the paste lands there. False, with Wispr still listening,
    /// if the panel isn't key within `keyWait` or `token` is superseded.
    private func stopWisprIntoPanel(_ token: Int) async -> Bool {
        guard await focusPanel(token) else { return false }
        if !pasted.isEmpty, let index = carried.firstIndex(where: \.awaitingPaste) {
            // An earlier hold's paste that landed during this one: its words, not this hold's.
            carried[index].take(pasted)
        }
        panel.clearText()
        if carried.contains(where: { $0.cancelled && $0.awaitingPaste }) {
            log("a cancelled hold's paste never landed; what lands after this hold's stop is this hold's")
        }
        carried.removeAll(where: \.cancelled)
        stopWispr()
        log("asked Wispr to stop into the panel")
        return true
    }

    /// Takes focus, asking again every `focusRetry`, until the panel is key; false after `keyWait` or once superseded.
    private func focusPanel(_ token: Int) async -> Bool {
        if !holdsFocus { takeFocus() }
        let deadline = clock.now() + timing.keyWait
        var asked = false
        while true {
            let limit = min(timing.focusRetry, deadline - clock.now())
            if await waitFor(limit, token, { self.panel.isKey }) { return true }
            guard token == hold, !Task.isCancelled, clock.now() < deadline else { return false }
            if !asked { log("capture panel not key yet; asking again") }
            asked = true
            panel.focus()
        }
    }

    /// While this hold's Wispr listens (its own paste comes only after its stop), each paste still owed to an earlier
    /// hold is taken by that hold as it lands, or no longer waited for once its deadline passes.
    private func takeOwedPastes(_ token: Int) async {
        while let index = carried.firstIndex(where: \.awaitingPaste) {
            let due = carried[index].stopped.map { $0 + timing.pasteDeadline } ?? clock.now()
            let landed = await settledPaste(after: 0, until: due, token)
            guard token == hold, !Task.isCancelled else { return }
            carried[index].awaitingPaste = false
            guard let landed else { continue }
            carried[index].take(landed.text)
            panel.clearText()
            log(carried[index].cancelled ? "discarded a cancelled hold's paste that landed during this hold"
                : "an earlier hold's paste landed during this hold")
        }
    }

    /// After this hold's stop: pastes still owed to earlier holds land first, each taken by its hold until its own
    /// deadline; what lands after them is this hold's. Nil if nothing of this hold's arrives by `pasteDeadline`.
    private func ownPaste(_ token: Int) async -> String? {
        let deadline = clock.now() + timing.pasteDeadline
        guard let consumed = await earlierPastes(token, while: { _ in true }) else { return nil }
        return await settledPaste(after: consumed, until: deadline, token)?.text
    }

    /// Pastes still owed to earlier holds, in order, while `include` takes the next one: each is taken by its hold as it
    /// lands, or no longer waited for once its deadline passes. The field length they took; nil once superseded.
    private func earlierPastes(_ token: Int, while include: (Carried) -> Bool) async -> Int? {
        var consumed = 0
        while let index = carried.firstIndex(where: \.awaitingPaste), include(carried[index]) {
            let due = carried[index].stopped.map { $0 + timing.pasteDeadline } ?? clock.now()
            let landed = await settledPaste(after: consumed, until: due, token)
            guard token == hold else { return nil }
            carried[index].awaitingPaste = false
            guard let landed else { continue }
            carried[index].take(landed.text)
            consumed = landed.length
            log("an earlier hold's paste landed after this hold's stop")
        }
        return consumed
    }

    /// Apple's transcript, or "" once `finishCeiling` passes.
    private func transcript(_ task: Task<String, Never>?) async -> String {
        guard let task else { return "" }
        let first = FirstOf()
        let text = await withCheckedContinuation { continuation in
            first.continuation = continuation
            Task { first.resume(await task.value) }
            Task { [timing] in
                await clock.sleep(timing.finishCeiling)
                first.resume(nil)
            }
        }
        if text == nil { log("no transcript within \(timing.finishCeiling); closing the pill") }
        return text ?? ""
    }

    /// The text past the field's first `consumed` characters once it stops changing, and the field's length then; nil if
    /// nothing arrives by `deadline` or the hold is superseded.
    private func settledPaste(after consumed: Int, until deadline: ContinuousClock.Instant, _ token: Int) async -> (text: String, length: Int)? {
        func tail(_ text: String) -> String { String(text.dropFirst(consumed)).trimmingCharacters(in: .whitespacesAndNewlines) }
        guard await waitFor(deadline - clock.now(), token, { !tail(self.panel.text).isEmpty }) else { return nil }
        log("Wispr text arrived")
        var last = panel.text
        for _ in 0..<8 {
            await clock.sleep(timing.settle)
            if panel.text == last { break }
            last = panel.text
        }
        return token == hold ? (tail(last), last.count) : nil
    }

    private var pasted: String { panel.text.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// After a cancel: keeps the hidden field focused until Wispr's paste (the words the user cancelled) lands there, not in
    /// the user's app, or `pasteDeadline` passes.
    private func discardLatePaste(_ token: Int) async {
        if let late = await settledPaste(after: 0, until: clock.now() + timing.pasteDeadline, token) {
            log("discarded cancelled Wispr text (\(late.text.count) characters)")
            panel.clearText()
            cancelledStopAt = nil
        }
        guard !Task.isCancelled, token == hold else { return }
        giveBackFocus()
    }

    private func giveBackFocus() {
        panel.hide()
        if let front {
            if focus.stardiveActive { focus.restore(front) } else { log("focus left where the user put it: the user moved to another app") }
        }
        front = nil
        holdsFocus = false
    }

    /// False at the deadline, on cancellation, or once a newer hold or a cancel supersedes `token`.
    private func waitFor(_ limit: Duration, _ token: Int, _ condition: () -> Bool) async -> Bool {
        let deadline = clock.now() + limit
        while !condition() {
            guard clock.now() < deadline, !Task.isCancelled, token == hold else { return false }
            await clock.sleep(timing.poll)
        }
        return token == hold
    }
}

/// A superseded hold's outcome, settled by whatever becomes of the hold that superseded it.
@MainActor
private final class Handoff {
    private var settled: PushToTalk.Outcome?
    private var waiting: CheckedContinuation<PushToTalk.Outcome, Never>?

    func resolve(_ outcome: PushToTalk.Outcome) {
        guard settled == nil else { return }
        settled = outcome
        waiting?.resume(returning: outcome)
        waiting = nil
    }

    func outcome() async -> PushToTalk.Outcome {
        if let settled { return settled }
        return await withCheckedContinuation { waiting = $0 }
    }
}

/// Resumes a continuation with whichever answer comes first.
@MainActor
private final class FirstOf {
    var continuation: CheckedContinuation<String?, Never>?

    func resume(_ value: String?) {
        continuation?.resume(returning: value)
        continuation = nil
    }
}
