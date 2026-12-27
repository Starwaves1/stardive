import CoreGraphics
import Foundation

/// Stardive's decisions about speech, sessions and replies, kept apart from the windows and processes that carry them out.
public struct Conductor: Sendable, Equatable {
    public enum Speech: Sendable, Equatable {
        case stop
        case startNew(String)
        case followUp(String)
        /// An answer with no task left to answer.
        case bareAnswer
        case endCall
        /// On a call, a stray bare answer is likely side talk.
        case ignore

    }

    /// A connector request waiting for the user's answer.
    public private(set) var pendingConnector: ConnectorRequest?

    /// After a spoken "always": the connector is allowed this session, and a click-only bubble offers to keep it.
    /// It holds nothing (speech goes on as usual, input tools keep working) and, unanswered, just closes.
    public private(set) var keepOffer: ConnectorRequest?

    public mutating func ask(for connector: Connector, reason: String, at now: Date) {
        keepOffer = nil
        pendingConnector = ConnectorRequest(connector: connector, reason: reason, asked: now)
    }

    public mutating func offerKeep(_ connector: Connector, at now: Date) {
        keepOffer = ConnectorRequest(connector: connector, reason: "keep it", asked: now)
    }

    public enum Click: Sendable, Equatable {
        case request(ConnectorRequest, ConnectorScope)
        /// Always, clicked on the keep-it bubble.
        case keep(Connector)
        /// Anything else clicked on the keep-it bubble: close it, change nothing.
        case dismissKeep
        case none
    }

    /// The user's click on the bubble showing: a waiting request, or the keep-it offer.
    public mutating func click(_ scope: ConnectorScope) -> Click {
        if let request = answerConnector(scope) { return .request(request, scope) }
        guard let offer = keepOffer else { return .none }
        keepOffer = nil
        return scope == .always ? .keep(offer.connector) : .dismissKeep
    }

    /// True when the keep-it offer has waited its minute and should close, saying nothing to Claude.
    public mutating func expireKeepOffer(at now: Date) -> Bool {
        guard let offer = keepOffer, now.timeIntervalSince(offer.asked) >= ConnectorRequest.timeout else { return false }
        keepOffer = nil
        return true
    }

    /// The request, the keep-it offer or the pause that was showing is gone with its task.
    public mutating func clearRequests() {
        pendingConnector = nil
        keepOffer = nil
        toolsRunning = 0
        stepSince = nil
        endOutage()
    }

    /// The user's click on the request, or nil if none is waiting.
    public mutating func answerConnector(_ scope: ConnectorScope) -> ConnectorRequest? {
        defer { pendingConnector = nil }
        return pendingConnector
    }

    /// A request unanswered for a minute counts as no.
    public mutating func expireConnector(at now: Date) -> ConnectorRequest? {
        guard let request = pendingConnector, now.timeIntervalSince(request.asked) >= ConnectorRequest.timeout else { return nil }
        pendingConnector = nil
        return request
    }

    public static let normalReplyWindow: TimeInterval = 180
    /// On a call the session lasts until this much quiet, so context carries across turns but side talk soon starts fresh.
    public static let callIdleGap: TimeInterval = 120
    public private(set) var onCall = false
    /// On calls, everything the user says needs "Stardive, …" first: new tasks and follow-ups alike.
    public var requireWakeWord = false
    /// After the wake word alone, or a request cut off at `UtteranceSegmenter.maxLength`, what the user starts saying within
    /// this long needs no wake word.
    public static let wakeGrace: TimeInterval = 5
    private struct WakePass: Sendable, Equatable {
        let until: Date
        /// Carried over a cut-off. It isn't carried again: with a TV on every utterance is cut off, and all of it would
        /// reach Claude.
        let isCarried: Bool
    }
    private var wakePass: WakePass?
    /// A Claude Code subtask is working: it isn't stuck however long it runs (Esc Esc and Stop still stop it).
    public var subtaskRunning = false
    /// A session started before the call hasn't been told it's on one.
    private var briefingOwed = false

    public static let bareAnswerReply = "That task ended. Say the whole thing."

    public private(set) var lifecycle: TaskLifecycle {
        didSet { if lifecycle.epoch != oldValue.epoch { grants.taskEnded() } }
    }
    /// Advances when a task starts or is ended on purpose (Stop, end call, quiet expiry), not when claude exits or never
    /// starts: a follow-up that failed on a dead claude is still the user's words, and may start a new task.
    public private(set) var taskNumber = 0
    public var replies = Replies()
    /// Once grants end when the task ends for good (the lifecycle's epoch moves), not when Claude merely asks the user
    /// something mid-task. This-session grants last until Stardive quits, the call ends, or 4 hours idle.
    public var grants = Grants()
    /// What the user said during the current task, for checking hosts the user named.
    public private(set) var saidThisTask: [String] = []
    private var secureInput = false
    private var lastActivity: Date?
    private var stallShown = false
    public static let stallLimit: TimeInterval = 60
    public static let stallNotice = "Seems stuck. Esc Esc to stop."
    public static let workingNotice = "working…"
    public static let progressDelay: TimeInterval = 1.5
    private var outage: Outage?
    private var toolsRunning = 0
    private var stepSince: Date?

    public init(lifecycle: TaskLifecycle = TaskLifecycle()) {
        self.lifecycle = lifecycle
    }

    /// A stop or an end-call phrase acts at once, even while a request waits: it never goes to the approval classifier.
    /// A bare "no" still does, as the user's answer to the request.
    public func skipsApproval(_ text: String) -> Bool {
        (Utterance.isStop(text) && !Utterance.isNo(text)) || (onCall && Utterance.isEndCall(text))
    }

    /// What finished speech does. A bare stop never waits for Claude. `spoken` is when the user said it, on a call.
    /// `isRetry`: these words were accepted once and their send failed, so they need no wake word.
    public mutating func heard(_ text: String, spoken: DateInterval? = nil, isRetry: Bool = false, at now: Date) -> Speech {
        if onCall, Utterance.isEndCall(text) { return .endCall }
        if Utterance.isStop(text) { return .stop }
        if lifecycle.destination(at: now) == .startNew, Utterance.isBareAnswer(text) { return onCall ? .ignore : .bareAnswer }
        var text = text
        if onCall, requireWakeWord {
            let spoken = spoken ?? DateInterval(start: now, duration: 0)
            guard let request = isRetry ? Utterance.afterWakeWord(text) ?? text : wakeWordRequest(text, spoken: spoken)
            else { return .ignore }
            text = request
        }
        replies.userAnswered()
        noteActivity(at: now)
        switch lifecycle.route(speechAt: now) {
        case .startNew:
            taskNumber += 1
            _ = replies.takeNote()
            briefingOwed = false
            saidThisTask = [text]
            return .startNew(text)
        case .followUp:
            saidThisTask.append(text)
            if briefingOwed {
                briefingOwed = false
                return .followUp("(Stardive: \(ClaudeCommand.callBriefing))\n\n\(text)")
            }
            return .followUp(replies.takeNote().map { "\($0)\n\n\(text)" } ?? text)
        }
    }

    /// What the user asked, if the user said the wake word or didn't need to; nil for side talk and for the wake word alone.
    private mutating func wakeWordRequest(_ text: String, spoken: DateInterval) -> String? {
        let pass = wakePass.flatMap { spoken.start <= $0.until ? $0 : nil }
        wakePass = nil
        let until = spoken.end + Self.wakeGrace
        if Utterance.isWakeWordAlone(text) {
            wakePass = WakePass(until: until, isCarried: false)
            return nil
        }
        let named = Utterance.afterWakeWord(text)
        guard let request = named ?? (pass == nil ? nil : text) else { return nil }
        if spoken.duration >= UtteranceSegmenter.maxLength, named != nil || pass?.isCarried == false {
            wakePass = WakePass(until: until, isCarried: true)
        }
        return request
    }

    public mutating func startCall() {
        guard !onCall else { return }
        onCall = true
        lifecycle.replyWindow = Self.callIdleGap
        briefingOwed = lifecycle.isActive
    }

    /// Ends the call and its session. True when there was a session to close.
    public mutating func endCall() -> Bool {
        guard onCall else { return false }
        onCall = false
        wakePass = nil
        briefingOwed = false
        lifecycle.replyWindow = Self.normalReplyWindow
        let hadSession = lifecycle.isActive
        taskNumber += 1
        clearRequests()
        grants.callEnded()
        if hadSession { lifecycle.sessionExited() }
        replies.sessionEnded()
        return hadSession
    }

    /// A follow-up that failed to send may be re-routed unless the task was ended on purpose (Stop, Esc Esc,
    /// end call, quiet expiry) or a newer task started meanwhile. claude exiting or never starting doesn't count.
    public func mayRetry(sentIn task: Int) -> Bool {
        taskNumber == task
    }

    public enum Escape: Sendable, Equatable { case stop, clearScreen }

    /// Esc Esc stops a task or a hold in progress; otherwise it clears what Stardive left on screen.
    public mutating func escapeTwice(listening: Bool) -> Escape {
        if listening || lifecycle.isActive { return .stop }
        replies.clear()
        return .clearScreen
    }

    /// Holding the talk key stops Claude mid-action, like Esc Esc. Not while a bubble waits for the user's answer, which the hold may
    /// be, nor once Claude has replied: the hold may be the user's follow-up, and stopping would lose the conversation.
    public var shouldStopOnTalkKey: Bool {
        guard pendingConnector == nil, keepOffer == nil else { return false }
        return subtaskRunning || (lifecycle.phase == .working && !lifecycle.resultPending)
    }

    public mutating func stopped(pointer: CGPoint, at now: Date) {
        taskNumber += 1
        wakePass = nil
        lifecycle.stop()
        clearRequests()
        replies.sessionEnded()
        replies.say(Bubble("Stopped."), pointer: pointer, at: now)
    }

    public mutating func finished(_ result: String, pointer: CGPoint, at now: Date) -> Int? {
        lifecycle.taskFinished(at: now)
        outage = nil
        return replies.finish(result, pointer: pointer, at: now)
    }

    /// Why an input tool must fail now instead of acting: a request waiting for the user's answer. The user's own mouse and keys never
    /// hold or stop Claude; only Esc Esc, a spoken stop, Stop, or holding the talk key (`shouldStopOnTalkKey`).
    public func inputHold() -> String? {
        pendingConnector != nil ? "waiting for the user's answer" : nil
    }

    /// Secure input hides keys from Stardive, so Esc Esc can't work; says so once each time it turns on during a task.
    public mutating func secureInput(_ on: Bool, pointer: CGPoint, at now: Date) {
        defer { secureInput = on }
        guard on, !secureInput, lifecycle.phase == .working else { return }
        replies.say(Bubble(Self.secureInputNotice), pointer: pointer, at: now)
    }

    public func named(host: String) -> Bool {
        URLGuard.wasSaid(host, in: saidThisTask)
    }

    public mutating func activity(at now: Date) {
        lifecycle.activity(at: now)
        noteActivity(at: now)
    }

    public mutating func toolStarted(at now: Date) {
        activity(at: now)
        if toolsRunning == 0 { stepSince = now }
        toolsRunning += 1
        replies.actionStarted(at: now)
    }

    public mutating func toolFinished(at now: Date) {
        activity(at: now)
        toolsRunning = max(toolsRunning - 1, 0)
        stepSince = toolsRunning > 0 ? now : nil
        if replies.current?.source == Self.workingNotice { replies.clear() }
    }

    /// A step running past `progressDelay` with nothing else on screen shows a small "working…".
    public mutating func checkProgress(pointer: CGPoint, at now: Date) {
        guard lifecycle.phase == .working, let since = stepSince, now.timeIntervalSince(since) >= Self.progressDelay,
              replies.current == nil else { return }
        replies.say(Bubble(Self.workingNotice), pointer: pointer, at: now)
    }

    private mutating func noteActivity(at now: Date) {
        grants.activity(at: now)
        lastActivity = now
        stallShown = false
        endOutage()
    }

    /// claude is trying again to get an answer. Once that has gone on for `unreachableAfter`, the user sees why it's quiet.
    public mutating func retrying(status: Int?, pointer: CGPoint, at now: Date) {
        guard lifecycle.phase == .working else { return }
        outage = Outage(since: outage?.since ?? now, status: status, shown: outage?.shown ?? false)
        checkUnreachable(pointer: pointer, at: now)
    }

    /// Shown once per outage, so closing the bubble keeps it closed.
    public mutating func checkUnreachable(pointer: CGPoint, at now: Date) {
        guard let outage, now.timeIntervalSince(outage.since) >= Self.unreachableAfter else { return }
        if !outage.shown || replies.current?.source == Self.unreachable {
            replies.unreachable(Self.unreachable, pointer: pointer, at: now)
        }
        self.outage?.shown = true
    }

    private struct Outage: Sendable, Equatable {
        let since: Date
        /// The last HTTP status; nil when nothing answered.
        let status: Int?
        var shown: Bool
    }

    public static let unreachableAfter: TimeInterval = 5
    public static let unreachable = "Provider unreachable."

    /// What a failed turn says: claude's own words, such as a usage limit, unless there are none or nothing answered.
    public func failure(_ result: String) -> String {
        if let outage, outage.status == nil { return Self.unreachable }
        return result.isEmpty ? "Something went wrong." : result
    }

    private mutating func endOutage() {
        guard outage != nil else { return }
        if replies.current?.source == Self.unreachable { replies.clear() }
        outage = nil
    }

    /// A working task with nothing from Claude for `stallLimit` says so once.
    public mutating func checkStall(pointer: CGPoint, at now: Date) {
        guard lifecycle.phase == .working, !subtaskRunning, !stallShown, outage == nil, let last = lastActivity, now.timeIntervalSince(last) >= Self.stallLimit else { return }
        stallShown = true
        replies.say(Bubble(Self.stallNotice), pointer: pointer, at: now)
    }

    public mutating func sessionExited() {
        lifecycle.sessionExited()
        clearRequests()
        replies.sessionEnded()
    }

    public mutating func couldNotStart() {
        sessionExited()
    }

    /// Every couple of seconds: notices secure input and a stall, and expires what ran out. True when the session went quiet
    /// and must be closed. With nothing to notice it leaves `self` equal to what it was, so the caller has nothing to redraw.
    public mutating func tick(secureInput on: Bool, pointer: CGPoint, at now: Date) -> Bool {
        secureInput(on, pointer: pointer, at: now)
        checkStall(pointer: pointer, at: now)
        return expireIfQuiet(at: now)
    }

    public mutating func expireIfQuiet(at now: Date) -> Bool {
        grants.expireIdle(at: now)
        guard lifecycle.expireIfQuiet(at: now) else { return false }
        taskNumber += 1
        clearRequests()
        replies.sessionEnded()
        return true
    }
}

extension Utterance {
    /// Only the user's call to Stardive: "Stardive", "Hey Star Dive", "Stardive? Stardive!".
    static func isWakeWordAlone(_ text: String) -> Bool {
        let words = words(text)
        return ["stardive", "dive"].contains(words.last)
            && words.allSatisfy { ["hey", "ok", "okay", "star", "stardive", "dive"].contains($0) }
    }
}

extension Conductor {
    public static let secureInputNotice = "Esc Esc is off here; hold the talk key and say stop"
}
