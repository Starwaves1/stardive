import CoreGraphics
import Foundation

/// Stardive's decisions about speech, sessions and replies, kept apart from the windows and processes that carry them out.
public struct Conductor: Sendable {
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

    /// What finished speech does. A bare stop never waits for Claude.
    public mutating func heard(_ text: String, at now: Date) -> Speech {
        if onCall, Utterance.isEndCall(text) { return .endCall }
        if Utterance.isStop(text) { return .stop }
        if lifecycle.destination(at: now) == .startNew, Utterance.isBareAnswer(text) { return onCall ? .ignore : .bareAnswer }
        var text = text
        if onCall, requireWakeWord {
            guard let rest = Utterance.afterWakeWord(text) else { return .ignore }
            text = rest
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

    public mutating func stopped(pointer: CGPoint, at now: Date) {
        taskNumber += 1
        lifecycle.stop()
        clearRequests()
        replies.sessionEnded()
        replies.say(Bubble("Stopped."), pointer: pointer, at: now)
    }

    public mutating func finished(_ result: String, pointer: CGPoint, at now: Date) -> Int? {
        lifecycle.taskFinished(at: now)
        return replies.finish(result, pointer: pointer, at: now)
    }

    /// Why an input tool must fail now instead of acting: a request waiting for the user's answer. The user's own mouse and keys never
    /// hold or stop Claude; only Esc Esc, a spoken stop, Stop, or holding the talk key (which pauses input while the user speaks).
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
    }

    /// A working task with nothing from Claude for `stallLimit` says so once.
    public mutating func checkStall(pointer: CGPoint, at now: Date) {
        guard lifecycle.phase == .working, !subtaskRunning, !stallShown, let last = lastActivity, now.timeIntervalSince(last) >= Self.stallLimit else { return }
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

    public mutating func expireIfQuiet(at now: Date) -> Bool {
        grants.expireIdle(at: now)
        guard lifecycle.expireIfQuiet(at: now) else { return false }
        taskNumber += 1
        clearRequests()
        replies.sessionEnded()
        return true
    }
}

extension Conductor {
    public static let secureInputNotice = "Esc Esc is off here; hold the talk key and say stop"
}
