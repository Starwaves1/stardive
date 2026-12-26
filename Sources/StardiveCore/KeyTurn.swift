import CoreGraphics
import Foundation

/// One thing Claude gives its window during a turn.
public enum TurnInput: Sendable, Equatable {
    /// At most `KeyTurn.chunk` characters, none of them a line break.
    case text(String)
    case key(KeyCombo)
    case click(CGPoint, MouseButton, count: Int)
}

/// How a turn went: the first `given` inputs were sent.
public struct Turn: Sendable, Equatable {
    public enum End: Sendable, Equatable {
        case done
        /// One of the user's keys or clicks was waiting, so the user's window went first. The rest needs another turn.
        case interrupted
        /// The keyboard couldn't be moved for sure: the rest needs a focus loan.
        case refused
        /// The last input was sent, but Claude's window showed no sign of it.
        case ignored
    }
    public let given: Int
    public let end: End

    public init(given: Int, end: End) { (self.given, self.end) = (given, end) }
}

/// Working in another window of the very app the user is typing in. An app has one key window, so Claude's becomes it for a
/// moment (about 0.1 s) while the user's keys and clicks wait, in order, and then go to the user's window as if nothing had happened.
/// Notifications and Accessibility lag behind, so every step is confirmed before the next.
public enum KeyTurn {
    /// Characters typed between looks at whether the user is waiting.
    public static let chunk = 8
    /// A turn begins once the user has pressed nothing for this long.
    public static let gap: TimeInterval = 0.12
    /// Someone typing without such a gap waits a moment instead: the user's keys are safe while they wait.
    static let gapWait: Duration = .seconds(1)
    /// A key pressed more recently is still on its way to the user's window.
    static let lastKey: TimeInterval = 0.015
    /// A key pressed just as the hold began may have slipped past it, and shows in the user's idle time this much later.
    static let secondLook: Duration = .milliseconds(8)
    /// Someone who has waited longer than this before anything was given goes first: going there and back would outlast the time
    /// the user's keys can be held.
    static let patience: TimeInterval = 0.08
    static let tries = 4
    /// Zen takes 65–155 ms.
    static let switchWait: Duration = .milliseconds(150)
    /// With `settle`, 0 of 88 keys went astray; with 15 ms, 1 of 245.
    static let backWait: Duration = .milliseconds(150)
    static let forceWait: Duration = .milliseconds(600)
    static let settle: Duration = .milliseconds(30)
    /// Once the user has waited this long, the user's window is asked back whatever the turn is doing, and nothing more is given.
    public static let overdue: TimeInterval = 0.25
    static let poll: Duration = .milliseconds(1)

    /// How long a turn waits for each thing. Tests pass their own.
    public struct Timing: Sendable {
        var gapWait = KeyTurn.gapWait
        /// How long a turn looks for its moment in all before there is none.
        var holdWait = KeyTurn.gapWait * 2
        var gapPoll: Duration = .milliseconds(3)
        var secondLook = KeyTurn.secondLook
        var switchWait = KeyTurn.switchWait
        var backWait = KeyTurn.backWait
        var forceWait = KeyTurn.forceWait
        var settle = KeyTurn.settle
        var poll = KeyTurn.poll

        public init() {}
    }

    public enum Side: Sendable, Equatable { case user, claudes }

    /// Gives `inputs` in one turn, calling `between` (with how many were given) before each but the first; what it throws
    /// ends the turn. The user is made to wait for the first one, up to `patience`, or it would never get anywhere beside a fast typist.
    public static func take(_ system: some TurnSystem, _ inputs: [TurnInput], timing: Timing = Timing(),
                            between: (Int) async throws -> Void) async throws -> Turn {
        for _ in 1...tries {
            let turn = try await takeOnce(system, inputs, timing, between: between)
            if turn.given > 0 || turn.end != .interrupted { return turn }
        }
        return Turn(given: 0, end: .refused)
    }

    private static func takeOnce(_ system: some TurnSystem, _ inputs: [TurnInput], _ timing: Timing,
                                 between: (Int) async throws -> Void) async throws -> Turn {
        guard await hold(system, timing) else { return Turn(given: 0, end: .refused) }
        defer { system.release() }
        var given = 0, end = Turn.End.refused
        var failure: Error?
        system.moveKeys(to: .claudes)
        if await FocusLoan.holds(within: timing.switchWait, poll: timing.poll, { system.hasKeys(.claudes) }) {
            end = .done
            do {
                giving: for input in inputs {
                    // First: it takes a moment, and the user may press something meanwhile.
                    if given > 0 { try await between(given) }
                    guard system.mayGive else { end = .refused; break }
                    if let waited = system.waited, given > 0 || waited > patience { end = .interrupted; break }
                    switch try await system.give(input) {
                    case .landed: given += 1
                    case .ignored:
                        given += 1
                        end = .ignored
                        break giving
                    case .tooLate:
                        end = .interrupted
                        break giving
                    }
                }
            } catch {
                failure = error
            }
        }
        system.moveKeys(to: .user)
        if await !FocusLoan.holds(within: timing.backWait, poll: timing.poll, { system.hasKeys(.user) }) {
            system.forceKeysBack()
            // Let go sooner, the user's keys would go to Claude's window. The tap has the last word (`HisKeys.longestWait`). A slow Mac gets
            // there here, and may take more turns.
            if await !FocusLoan.holds(within: timing.forceWait, poll: timing.poll, { system.hasKeys(.user) }), end == .interrupted { end = .refused }
        }
        try? await Task.sleep(for: timing.settle)
        // A menu Claude's click was slow to open may have taken the keyboard meanwhile.
        if !system.hasKeys(.user), await FocusLoan.holds(within: timing.forceWait, poll: timing.poll, { system.hasKeys(.user) }) {
            try? await Task.sleep(for: timing.settle)
        }
        if let failure { throw failure }
        return Turn(given: given, end: end)
    }

    /// Holds the user's keys once the user pauses. False, with nothing held, when this is no time for a turn.
    private static func hold(_ system: some TurnSystem, _ timing: Timing) async -> Bool {
        let start = ContinuousClock.now
        while ContinuousClock.now - start < timing.holdWait, system.mayGive {
            // Beside someone who never pauses, right after a key leaves the longest until the next.
            let isLate = ContinuousClock.now - start >= timing.gapWait
            let idle = system.idle()
            if idle >= gap || isLate && idle >= lastKey && idle < lastKey * 2 {
                guard system.begin(), system.hold() else { return false }
                try? await Task.sleep(for: timing.secondLook)
                if system.idle() >= (isLate ? lastKey : gap) { return true }
                system.release()
            }
            try? await Task.sleep(for: timing.gapPoll)
        }
        return false
    }
}

/// The system calls a turn is made of.
public protocol TurnSystem {
    /// Seconds since the user last pressed or let go of a key or mouse button.
    func idle() -> TimeInterval
    /// Notes which window and field the user is in. False when no turn may start: a menu or list is open there, the user is holding a mouse
    /// button, the user moved to another app or to Claude's window, or Stardive is stopping. Comes before `hold`, since it takes a while.
    func begin() -> Bool
    /// Makes the user's keys and clicks wait. False when they can't be.
    func hold() -> Bool
    func release()
    /// Seconds since the first thing the user pressed during this hold; nil while the user pressed nothing.
    var waited: TimeInterval? { get }
    /// Asks the app to make that window its key window, without raising it.
    func moveKeys(to side: KeyTurn.Side)
    /// Whether that window, and on the user's side the very field the user was in, has the keyboard.
    func hasKeys(_ side: KeyTurn.Side) -> Bool
    /// Raises the user's window, for when asking didn't do it.
    func forceKeysBack()
    /// False once Claude's window has a password field focused, where the user's keys can't be held, or Stardive is stopping.
    var mayGive: Bool { get }
    /// Sends `input` to Claude's window and waits until it arrived.
    func give(_ input: TurnInput) async throws -> TurnGift
}

/// What became of an input given in a turn.
public enum TurnGift: Sendable, Equatable {
    case landed
    /// Sent, but Claude's window shows no sign of it.
    case ignored
    /// Not sent: the user has waited so long that the user's window was asked back.
    case tooLate
}

/// Lets this process end, but never in the middle of a turn: Claude's window would keep the user's keyboard. Once it is leaving no turn
/// begins, and the running one gives nothing more.
public final class TurnGate: @unchecked Sendable {
    private let lock = NSLock()
    private let exit: @Sendable () -> Void
    private var running = 0
    private var leaving = false

    public init(exit: @escaping @Sendable () -> Void) { self.exit = exit }

    public var isLeaving: Bool { lock.withLock { leaving } }

    /// False when no turn may begin. Every true needs an `end`.
    public func begin() -> Bool {
        lock.withLock {
            if !leaving { running += 1 }
            return !leaving
        }
    }

    public func end() {
        if lock.withLock({ running -= 1; return leaving && running == 0 }) { exit() }
    }

    /// Ends the process now, or as soon as the running turn is over.
    public func leave() {
        if lock.withLock({ leaving = true; return running == 0 }) { exit() }
    }
}

/// What happens to one of the user's events while the user's keys go straight to the user's app (`HisKeys.reroute`).
public enum KeyReroute: Sendable, Equatable {
    /// Goes on as it is: modifiers (the user's talk key), key and button releases it has no say in, and Stardive's own events.
    case pass
    /// Posted to the user's app alone.
    case toHisApp
    /// The user wants something else than to type: Claude's menu closes first, then it goes on as it is.
    case closesMenu

    public init(_ type: CGEventType, keyCode: CGKeyCode, flags: CGEventFlags) {
        switch type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown: self = .closesMenu
        case .keyDown, .keyUp:
            let isPlain = flags.intersection([.maskCommand, .maskControl]).isEmpty && keyCode != KeyCombo.keyCodes["esc"]
            self = isPlain ? .toHisApp : type == .keyDown ? .closesMenu : .pass
        default: self = .pass
        }
    }

    /// When a reroute ends because the user did something else than type.
    public enum Ending: Sendable, Equatable {
        /// At once, wherever the keyboard is: a click says where the user wants to be.
        case always
        /// Once Claude's app has let go of the keyboard.
        case onceHis
        /// Claude's menu may still be on its way. It does end if the shortcut took the user elsewhere (`isElsewhere`).
        case never
    }

    /// `claudes` is 0 for an app that is only being opened: no menu can be on its way there.
    public static func ending(isClick: Bool, claudes: Int32, claudesAppHasKeyboard: Bool) -> Ending {
        if isClick { return .always }
        if claudesAppHasKeyboard { return .onceHis }
        return claudes == 0 ? .always : .never
    }

    /// Whether the keyboard has gone to something that is neither the user's app nor Claude's, Spotlight for one: the user's letters belong there.
    public static func isElsewhere(_ focused: Int32?, theirs: Int32, claudes: Int32) -> Bool {
        focused.map { $0 != theirs && $0 != claudes } ?? false
    }

    /// Whether to go on rerouting, `sinceClosed` after Claude's menu was last open: its app may keep the keyboard a moment, but one
    /// that stays in front may be where the user went himself.
    public static func goesOn(menuOpen: Bool, claudesAppHasKeyboard: Bool, sinceClosed: Duration) -> Bool {
        menuOpen || claudesAppHasKeyboard && sinceClosed < .seconds(1)
    }
}
