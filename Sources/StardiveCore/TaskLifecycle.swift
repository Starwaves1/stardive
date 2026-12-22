import Foundation

/// Decides what speech does and when a session ends.
/// Speech during a task, or while the agent waits for an answer, goes to the same session.
/// After Stop, a session exit, or `replyWindow` of quiet after a finished task, speech starts a new task.
public struct TaskLifecycle: Sendable, Equatable {
    public enum Phase: Sendable, Equatable {
        case idle
        case working
        case awaitingReply(since: Date)
        case stopped
    }

    public enum Route: Sendable, Equatable {
        case startNew
        case followUp
    }

    public private(set) var phase: Phase = .idle
    /// Messages sent whose result hasn't come back. A follow-up sent between turns gets its own result; one sent
    /// during tool use is folded into the running turn and doesn't.
    public private(set) var pending = 0
    /// A result arrived with messages still pending; with no activity for `foldWindow` after it, they were folded in.
    private var unconfirmedResult: Date?
    private var lastActivity: Date?
    public let foldWindow: TimeInterval = 5
    /// Advances whenever a task ends or a new one starts. Drawings on screen belong to one epoch.
    public private(set) var epoch = 0
    public var replyWindow: TimeInterval

    public init(replyWindow: TimeInterval = 180) {
        self.replyWindow = replyWindow
    }

    public var isActive: Bool {
        switch phase {
        case .working, .awaitingReply: true
        case .idle, .stopped: false
        }
    }

    /// Where speech at `now` would go, without sending it.
    public func destination(at now: Date) -> Route {
        switch phase {
        case .working: .followUp
        case .awaitingReply(let since): now.timeIntervalSince(since) < replyWindow ? .followUp : .startNew
        case .idle, .stopped: .startNew
        }
    }

    /// Where finished speech goes. Expired reply windows start fresh.
    public mutating func route(speechAt now: Date) -> Route {
        let route = destination(at: now)
        phase = .working
        if route == .startNew {
            epoch += 1
            pending = 0
        }
        unconfirmedResult = nil
        pending += 1
        return route
    }

    /// A result came back while a message of the user's still waits for its own: Claude may be done, so it isn't acting now.
    public var resultPending: Bool { unconfirmedResult != nil }

    /// A result came back; the task waits for the user only once every message has its answer.
    public mutating func taskFinished(at now: Date) {
        pending = max(pending - 1, 0)
        guard phase == .working else { return }
        if pending == 0 {
            phase = .awaitingReply(since: now)
        } else {
            unconfirmedResult = now
        }
    }

    /// Claude did something (a new turn's init, text or a tool), so the session is on a turn again.
    public mutating func activity(at now: Date) {
        unconfirmedResult = nil
        lastActivity = now
        if case .awaitingReply = phase { phase = .working }
    }

    /// True when the session should be closed because nobody answered in time.
    public mutating func expireIfQuiet(at now: Date) -> Bool {
        if phase == .working, let result = unconfirmedResult, now.timeIntervalSince(result) >= foldWindow {
            pending = 0
            unconfirmedResult = nil
            phase = .awaitingReply(since: result)
        }
        guard case .awaitingReply(let since) = phase, now.timeIntervalSince(max(since, lastActivity ?? since)) >= replyWindow else { return false }
        phase = .idle
        epoch += 1
        return true
    }

    public mutating func stop() {
        phase = .stopped
        epoch += 1
        pending = 0
    }

    public mutating func sessionExited() {
        pending = 0
        guard phase != .stopped else { return }
        phase = .idle
        epoch += 1
    }
}
