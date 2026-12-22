import Foundation

/// The call toggle: two clean taps of one modifier key. A tap is that key alone, down and up within `tapMax`;
/// a second tap starting within `gap` of the first one's release toggles. Any other key, modifier or mouse button in between,
/// or holding the key, breaks it. The caller drops events Stardive posted itself.
public struct DoubleTap: Sendable, Equatable {
    public enum Event: Sendable, Equatable {
        case down(Double), up(Double), other
    }

    public static let tapMax = 0.25
    public static let gap = 0.4

    private var downAt: Double?
    private var clean = false
    private var lastTapEnd: Double?

    public init() {}

    /// True when this event completes a double tap.
    public mutating func feed(_ event: Event) -> Bool {
        switch event {
        case .down(let t):
            downAt = t
            clean = true
            return false
        case .other:
            clean = false
            lastTapEnd = nil
            return false
        case .up(let t):
            defer { downAt = nil }
            guard let start = downAt, clean, t - start < Self.tapMax else {
                lastTapEnd = nil
                return false
            }
            if let last = lastTapEnd, start - last <= Self.gap {
                lastTapEnd = nil
                return true
            }
            lastTapEnd = t
            return false
        }
    }
}

/// Which modifier's double tap toggles a call (`call_hotkey`). Right ⌥ is push-to-talk, so it can't be one.
public enum CallHotkey: String, Sendable {
    case rightCommand = "right_command", rightControl = "right_control", rightShift = "right_shift", off

    /// Virtual key code and its device-specific flag bit.
    public var key: (code: UInt16, mask: UInt)? {
        switch self {
        case .rightCommand: (54, 0x10)
        case .rightControl: (62, 0x2000)
        case .rightShift: (60, 0x04)
        case .off: nil
        }
    }
}

/// Cuts continuous speech into utterances: one ends after `silence` with no new words.
public struct UtteranceSegmenter: Sendable, Equatable {
    public var silence: TimeInterval
    /// With a TV or music on, the quiet never comes; an utterance ends anyway after this long.
    public static let maxLength: TimeInterval = 25
    private var transcript = Transcript()
    private var lastHeard: Date?
    private var firstHeard: Date?

    public init(silence: TimeInterval = 0.9) {
        self.silence = silence
    }

    /// What the user is saying so far.
    public var partial: String { transcript.text }

    public mutating func heard(_ result: String, segmentEnded: Bool = false, at now: Date) {
        let before = transcript.text
        transcript.receive(result, segmentEnded: segmentEnded)
        if transcript.text != before {
            lastHeard = now
            firstHeard = firstHeard ?? now
        }
    }

    /// The finished utterance, once the user has been quiet for `silence`, or once it has run for `maxLength`.
    public mutating func finished(at now: Date) -> String? {
        guard let last = lastHeard, let first = firstHeard, !partial.isEmpty else { return nil }
        let quiet = now.timeIntervalSince(last) >= silence - 1e-6
        guard quiet || now.timeIntervalSince(first) >= Self.maxLength else { return nil }
        defer { reset() }
        return partial
    }

    public mutating func reset() {
        transcript = Transcript()
        lastHeard = nil
        firstHeard = nil
    }
}

extension Utterance {
    /// What follows "Stardive", "hey Stardive" or "OK Stardive" at the start, or nil when it doesn't start that way.
    /// "Star dive" (dictation may split it) and the old name "Dive" count too.
    public static func afterWakeWord(_ text: String) -> String? {
        let pattern = /^\s*(?:(?:hey|ok|okay)[,\s]+)?(?:star[\s-]*)?dive\b[,.!:\s]*/.ignoresCase()
        guard let match = text.firstMatch(of: pattern) else { return nil }
        let rest = String(text[match.range.upperBound...])
        return rest.isEmpty ? nil : rest
    }

    /// "End call", "hang up", "end the call".
    public static func isEndCall(_ text: String) -> Bool {
        let words = words(text).filter { !["the", "please", "stardive", "star", "dive", "ok", "okay"].contains($0) }
        return words == ["end", "call"] || words == ["hang", "up"] || words == ["stop", "call"]
    }
}

/// Other apps' calls, as they bear on Stardive's call. A call already going when the user started Stardive's is the user's choice
/// (the user started ours anyway), so that app doesn't pause ours. The excuse is per app (`AudioUser.callKey`: bundle id, else
/// pid) and outlasts a brief mute,
/// device change or push-to-talk: it ends once the app has been off the mic for `releaseAfter`, and its next call pauses.
public struct OtherCallWatch: Sendable, Equatable {
    public static let releaseAfter: TimeInterval = 10
    /// Excused call keys → when each was last on the mic.
    private var excused: [String: Date]

    public init(presentAtStart: [String], at now: Date) {
        excused = Dictionary(presentAtStart.map { ($0, now) }, uniquingKeysWith: { a, _ in a })
    }

    /// Checked every second with the call keys of the apps on the mic now: true when one of them should pause
    /// Stardive's call.
    public mutating func pauses(_ present: [String], at now: Date) -> Bool {
        for id in present where excused[id] != nil { excused[id] = now }
        excused = excused.filter { now.timeIntervalSince($0.value) < Self.releaseAfter }
        return present.contains { excused[$0] == nil }
    }

    public func isExcused(_ bundleID: String) -> Bool { excused[bundleID] != nil }
}

/// The call as the pill shows it.
public enum CallStatus: Sendable, Equatable {
    case off
    case listening(partial: String)
    /// Another app holds the mic for a call, so Stardive isn't listening.
    case paused
    /// The user is dictating with Wispr or macOS dictation, so Stardive isn't listening.
    case dictating
    /// The mic changed or the recognizer failed; listening restarts.
    case reconnecting
    /// The call started or resumed and the mic is opening (a Bluetooth headset can take seconds to switch).
    case connecting

    public enum Change: Sendable, Equatable { case pause, resume }

    /// Anything but off: the call owns the mic, so a push-to-talk hold can't start.
    public var isActive: Bool { self != .off }

    /// The mic opened. True, and listening, when the call was still waiting for it; false when it was ended or paused
    /// in the meantime, and the open is dropped.
    public mutating func connected() -> Bool {
        switch self {
        case .connecting, .reconnecting:
            self = .listening(partial: "")
            return true
        default:
            return false
        }
    }

    /// Checked every second on a call: pause while another app is on a call or the user's dictating, resume (by opening the
    /// mic again) when it ends.
    public mutating func update(otherCall: Bool, dictating: Bool) -> Change? {
        let wanted: CallStatus? = otherCall ? .paused : dictating ? .dictating : nil
        switch (self, wanted) {
        case (.listening, let pause?), (.connecting, let pause?), (.reconnecting, let pause?):
            self = pause
            return .pause
        case (.paused, nil), (.dictating, nil):
            self = .connecting
            return .resume
        case (.paused, let pause?), (.dictating, let pause?):
            self = pause
            return nil
        default:
            return nil
        }
    }

    public mutating func otherCall(_ present: Bool) -> Change? {
        update(otherCall: present, dictating: false)
    }

    public var pausedText: String? {
        switch self {
        case .paused: "Paused, you're in another call"
        case .dictating: "Paused while you dictate"
        case .reconnecting: "Reconnecting…"
        case .connecting: "Connecting…"
        default: nil
        }
    }

    public static let pausedText = "Paused, you're in another call"
}

/// Each opening of the call's mic (start, resume, reconnect) is an attempt. Opening is asynchronous, so an attempt can
/// finish after the call ended, paused or opened again; only the current one may take the mic.
public struct CallAttempts: Sendable, Equatable {
    public private(set) var current: UInt64 = 0

    public init() {}

    /// A new attempt, superseding any still in flight.
    public mutating func begin() -> UInt64 {
        current &+= 1
        return current
    }

    /// The call ended or paused: no attempt in flight may take the mic.
    public mutating func invalidate() { current &+= 1 }

    public func isCurrent(_ attempt: UInt64) -> Bool { attempt == current }
}

/// What the user is saying right now on a call: Stardive's input waits while the user speaks, and a stop phrase acts on the partial
/// transcript once it has stood for `stopHold` (so a passing "stop…" in "stop the music" doesn't fire).
public struct CallSpeech: Sendable, Equatable {
    public static let stopHold: TimeInterval = 0.3

    public private(set) var speaking = false
    private var stopSince: Date?

    public init() {}

    /// A new partial transcript. True when the task should stop now.
    public mutating func partial(_ text: String, at now: Date) -> Bool {
        speaking = !text.isEmpty
        guard Utterance.isStop(text) else {
            stopSince = nil
            return false
        }
        stopSince = stopSince ?? now
        return due(at: now)
    }

    /// Checked between partials.
    public func due(at now: Date) -> Bool {
        stopSince.map { now.timeIntervalSince($0) >= Self.stopHold - 1e-6 } ?? false
    }

    /// The utterance ended (sent, or acted on as a stop).
    public mutating func resolved() {
        speaking = false
        stopSince = nil
    }
}
