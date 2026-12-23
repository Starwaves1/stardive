import Foundation

/// Whether the talk key is held, from key events alone: no key-state poll (it reads released without Input Monitoring).
/// A missed key-up is recovered by the next event that proves it: another down edge, or a hardware modifier change
/// with the talk key's bit clear.
///
/// A modifier talk key is also a chord key: right ⌥ + a key is the user's app's shortcut, not dictation. Its hold begins only
/// once `chordGrace` passes with nothing else pressed (`pending`), and any real key but Esc, or any modifier, while it is
/// held turns it into a chord (`chorded`), which never begins or ends a hold. F13–F20 are never chords and begin at once.
public struct TalkKeyTracker: Sendable, Equatable {
    public enum Phase: Sendable, Equatable {
        case idle
        /// A modifier talk key is down alone; it becomes a hold when the grace passes.
        case pending
        case live
        /// Pressed together with something else: a shortcut. Its key-up says nothing.
        case chorded
    }

    public enum Action: Sendable, Equatable {
        case none
        /// Start the chord grace; call `graceElapsed()` when it passes.
        case arm
        case began
        case ended
        /// The previous hold's key-up was missed: end it, then begin the new one.
        case restarted
        /// A chord before the grace passed: no hold began, so there is nothing to end.
        case cancelledPending
        /// A chord during the hold: drop it, sending nothing.
        case cancelledLive
    }

    public private(set) var phase = Phase.idle
    public var isHolding: Bool { phase == .live }
    private var lastDown: TimeInterval?
    /// The held key is a modifier, so the hold can still turn into a chord.
    private var chordable = false

    public init() {}

    /// How long the talk key must be down, from the key-down itself, before it stops what Claude is doing.
    public static let stopHold: Duration = .milliseconds(250)

    /// What is left of `stopHold` when the hold begins: a modifier talk key has already waited out `chordGrace`.
    public static func stopHoldDelay(for talkKey: TalkKey, chordGrace: Duration) -> Duration {
        max(.zero, stopHold - (talkKey.modifier == nil ? .zero : chordGrace))
    }

    /// A down or up edge of `talkKey` (`TalkKey.edge`), stamped with the event's timestamp; `flags` is the event's
    /// `modifierFlags`, telling which other modifiers were already down.
    public mutating func feed(_ edge: TalkKey.Edge, at timestamp: TimeInterval, flags: UInt = 0, talkKey: TalkKey) -> Action {
        switch edge {
        case .down:
            guard lastDown != timestamp else { return .none }
            lastDown = timestamp
            chordable = talkKey.modifier != nil
            let wasLive = phase == .live
            guard chordable else {
                phase = .live
                return wasLive ? .restarted : .began
            }
            if talkKey.otherModifiersHeld(flags) {
                phase = .chorded
                return wasLive ? .ended : .none
            }
            if wasLive { return .restarted }
            phase = .pending
            return .arm
        case .up:
            defer { phase = .idle }
            return phase == .live ? .ended : .none
        }
    }

    /// The chord grace passed with the talk key still down alone.
    public mutating func graceElapsed() -> Action {
        guard phase == .pending else { return .none }
        phase = .live
        return .began
    }

    /// Esc's key code. Never a chord: Esc Esc is how the user cancels a hold, which swallows Wispr's paste into the panel.
    public static let escape: UInt16 = 53

    /// A key-down that isn't the talk key's. Only the user's own keyboard counts: Wispr's synthetic ⌘V never makes a chord.
    public mutating func chordKey(_ keyCode: UInt16, hardware: Bool, isRepeat: Bool) -> Action {
        guard hardware, !isRepeat, keyCode != Self.escape else { return .none }
        return chord()
    }

    /// Another modifier went down on the user's keyboard while the talk key was held.
    public mutating func otherModifierDown(hardware: Bool) -> Action {
        guard hardware else { return .none }
        return chord()
    }

    /// A click (not one Stardive posted) before the grace passed: right ⌥ + click is a shortcut.
    public mutating func pointerClick() -> Action {
        guard phase == .pending else { return .none }
        phase = .chorded
        return .cancelledPending
    }

    /// Any flagsChanged event that isn't the talk key's own edge. Only a hardware event counts: a synthetic one
    /// (Wispr's ⌘V) carries whatever flags its poster set, so its flags prove nothing.
    public mutating func flagsChanged(_ flags: UInt, hardware: Bool, talkKey: TalkKey) -> Action {
        guard hardware, let (_, mask) = talkKey.modifier else { return .none }
        guard flags & mask != 0 else {
            // The talk key's up was missed.
            defer { phase = .idle }
            return phase == .live ? .ended : .none
        }
        return talkKey.otherModifiersHeld(flags) ? otherModifierDown(hardware: true) : .none
    }

    /// Forgets the hold (talk key changed, hold cancelled elsewhere), and any pending or chorded press. True when a hold
    /// was running.
    @discardableResult
    public mutating func reset() -> Bool {
        defer { self = TalkKeyTracker() }
        return isHolding
    }

    private mutating func chord() -> Action {
        switch phase {
        case .pending:
            phase = .chorded
            return .cancelledPending
        case .live where chordable:
            phase = .chorded
            return .cancelledLive
        default:
            return .none
        }
    }
}

extension TalkKey {
    /// Device-specific bits of every modifier key: left/right ⌃ ⇧ ⌘ ⌥.
    private static let deviceModifierBits: UInt = 0x1 | 0x2 | 0x4 | 0x8 | 0x10 | 0x20 | 0x40 | 0x2000
    private static let shift: UInt = 0x20000, control: UInt = 0x40000, option: UInt = 0x80000, command: UInt = 0x100000
    private static let function: UInt = 0x800000

    /// `flags` (an event's `modifierFlags`) show a modifier down besides this key: ⌘ ⇧ ⌃ fn, or the other side's key of
    /// the same kind. Caps Lock doesn't count. Always false for F13–F20.
    public func otherModifiersHeld(_ flags: UInt) -> Bool {
        guard let (_, mask) = modifier else { return false }
        let own: UInt = switch self {
        case .rightOption: Self.option
        case .rightCommand: Self.command
        default: Self.control
        }
        let others = (Self.deviceModifierBits & ~mask) | ((Self.shift | Self.control | Self.option | Self.command) & ~own) | Self.function
        return flags & others != 0
    }
}
