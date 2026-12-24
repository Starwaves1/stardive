import AppKit
import Carbon.HIToolbox
import StardiveCore

/// The user's keyboard and mouse buttons, for the moments Claude's input could get between them and the user's window: one event tap on its
/// own thread, enabled only for those moments. Events Stardive posted pass it untouched.
final class HisKeys: @unchecked Sendable {
    static let shared = HisKeys()
    /// The longest any of the user's events waits for a turn, whatever Claude is doing. A turn ends once the user's window has the keyboard;
    /// only an app that hangs takes this long.
    static let longestWait: TimeInterval = 0.6
    /// How long one of the user's shortcuts or clicks waits for Claude's menu to close.
    static let menuWait: TimeInterval = 0.25

    /// Guards everything below; signalled when a hold ends.
    private let state = NSCondition()
    private var tap: CFMachPort?
    private var isHolding = false
    private var isRetired = false
    private var whenOverdue: (@Sendable () -> Void)?
    private var firstHeld: Date?
    /// Tells an event waiting for one release from the hold that may follow right behind it.
    private var releases = 0
    private var isOneWaiting = false
    private var lastPassed = Date.distantPast
    /// Where the user's letters go: the app the user was in when Claude's input began, and the app that input was for.
    private var route: (theirs: pid_t, claudes: pid_t)?
    private var reroutes = 0
    private var uses = 0

    /// Password fields hide the user's keys from every tap, so nothing can be held or rerouted then.
    private var isAvailable: Bool { !IsSecureEventInputEnabled() && state.withLock { makeTap() } }

    // MARK: Holding

    /// The user's keys and mouse buttons wait from now on, in order. False when they can't be made to. `whenOverdue` gives the user the user's window
    /// back when something the user pressed has waited for `KeyTurn.overdue`, as when the app hangs.
    func hold(whenOverdue: @escaping @Sendable () -> Void) -> Bool {
        guard isAvailable else { return false }
        state.withLock {
            (isHolding, firstHeld, self.whenOverdue) = (true, nil, whenOverdue)
            enable()
        }
        return true
    }

    /// Lets everything that waited go on as it was.
    func release() {
        state.withLock {
            isHolding = false
            releases += 1
            state.broadcast()
        }
        disableWhenUnused()
    }

    /// Seconds since the first of the user's events that waited in this hold.
    var waited: TimeInterval? { state.withLock { firstHeld.map { Date().timeIntervalSince($0) } } }

    /// Seconds since one of the user's events last went on to the user's window. The system's own clocks don't count one that waits.
    var idle: TimeInterval { state.withLock { isOneWaiting ? 0 : Date().timeIntervalSince(lastPassed) } }

    // MARK: Rerouting

    /// From now until `endReroute`, what the user types goes straight to `the user's` app, whichever app has the keyboard: `claudes` is about
    /// to open a menu or come forward. A shortcut, esc or a click of the user's closes that menu and ends it. False when it can't be done.
    func reroute(to theirs: pid_t, around claudes: pid_t) -> Bool {
        guard isAvailable else { return false }
        let name = { (pid: pid_t) in NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "pid \(pid)" }
        let (to, around) = (name(theirs), name(claudes))
        StardiveLog.shared.write("mcp", "the user's keys go straight to \(to) while Claude's input is in \(around)")
        state.withLock {
            reroutes += 1
            route = (theirs, claudes)
            enable()
        }
        return true
    }

    var reroutedTo: pid_t? { state.withLock { route?.theirs } }

    func endReroute() {
        state.withLock {
            reroutes -= 1
            if reroutes == 0 { route = nil }
        }
        disableWhenUnused()
    }

    // MARK: The tap

    private static let events: [CGEventType] = [
        .keyDown, .keyUp, .flagsChanged, .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp,
    ]

    /// Creates the tap, disabled, the first time.
    private func makeTap() -> Bool {
        if tap != nil { return true }
        tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: Self.events.reduce(0) { $0 | 1 << $1.rawValue },
            callback: { _, type, event, _ in HisKeys.shared.handle(type, event) }, userInfo: nil)
        guard let tap else { return false }
        CGEvent.tapEnable(tap: tap, enable: false)
        atexit { HisKeys.shared.retire() }
        nonisolated(unsafe) let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        let thread = Thread {
            CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
            CFRunLoopRun()
        }
        thread.qualityOfService = .userInteractive
        thread.start()
        return true
    }

    /// This process is ending. A key on its way through the tap would end with it (5 keys in 917 exits beside a fast typist).
    private func retire() {
        state.withLock {
            isRetired = true
            if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        }
        usleep(30_000)
    }

    private func enable() {
        uses += 1
        if let tap, !isRetired { CGEvent.tapEnable(tap: tap, enable: true) }
    }

    /// A moment later, once what waited is through; the next use is often right behind.
    private func disableWhenUnused() {
        let ticket = state.withLock { uses }
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) { [self] in
            state.withLock {
                guard uses == ticket, !isHolding, route == nil, let tap else { return }
                CGEvent.tapEnable(tap: tap, enable: false)
            }
        }
    }

    /// Runs on the tap's thread, one event at a time: while one waits here, macOS keeps the ones behind it in order.
    private func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            state.withLock { if isHolding || route != nil { enable() } }
            return pass
        }
        guard !isStardiveEvent(userData: event.getIntegerValueField(.eventSourceUserData)) else { return pass }
        switch (waitForRelease(), KeyReroute(type, keyCode: CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode)), flags: event.flags)) {
        case (let route?, .toHisApp):
            // The user's app quit, or the user switched to another one. (An app being launched for Claude has no pid yet.)
            guard kill(route.theirs, 0) == 0, route.claudes == 0 || [route.theirs, route.claudes].contains(LiveDesktop.frontPID()) else {
                state.withLock { self.route = nil }
                return pass
            }
            guard let copy = event.copy() else { return pass }
            copy.postToPid(route.theirs)
            return nil
        case (let route?, .closesMenu):
            takeOver(route, isClick: type != .keyDown)
            return pass
        default:
            return pass
        }
    }

    /// Waits while the user's keys are held, at most `longestWait`: past that they are the user's again, whatever Claude is doing.
    private func waitForRelease() -> (theirs: pid_t, claudes: pid_t)? {
        state.withLock {
            if isHolding {
                let start = Date(), release = releases
                (firstHeld, isOneWaiting) = (firstHeld ?? start, true)
                while releases == release {
                    let isOverdue = Date().timeIntervalSince(start) >= KeyTurn.overdue
                    if state.wait(until: start.addingTimeInterval(isOverdue ? Self.longestWait : KeyTurn.overdue)) { continue }
                    if isOverdue {
                        isHolding = false
                        break
                    }
                    DispatchQueue.global(qos: .userInteractive).async { [self, whenOverdue] in
                        if state.withLock({ releases == release }) { whenOverdue?() }
                    }
                }
                isOneWaiting = false
            }
            lastPassed = Date()
            return route
        }
    }

    /// The user pressed a shortcut or esc, or clicked: `app`'s menu closes and the keyboard is the user's again before that goes on. The menu's
    /// window fades for longer than that. The asking runs elsewhere, since an app that hangs would answer too late. If the keyboard
    /// isn't back in time after a key, the user's letters keep going to the user's app until it is.
    private func takeOver(_ route: (theirs: pid_t, claudes: pid_t), isClick: Bool) {
        let app = route.claudes
        let isMenuOpen = LiveDesktop.isMenuOpen(by: app)
        let ending = KeyReroute.ending(isClick: isClick, claudes: app, claudesAppHasKeyboard: isMenuOpen || LiveDesktop.frontPID() == app)
        var isHis = false
        if isMenuOpen || ending == .onceHis {
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInteractive).async {
                if isMenuOpen { LiveDesktop.pressEscape(in: app) }
                let deadline = Date().addingTimeInterval(Self.menuWait)
                while Date() < deadline {
                    if LiveDesktop.focusedPID() != app { return _ = done.signal() }
                    usleep(5000)
                }
            }
            isHis = done.wait(timeout: .now() + Self.menuWait) == .success
        }
        if ending == .always || ending == .onceHis && isHis { state.withLock { self.route = nil } }
        if ending == .never { endIfElsewhere(route) }
    }

    /// How long a shortcut of the user's gets to bring something else forward.
    private static let elsewhereWait: TimeInterval = 1

    /// The shortcut goes on meanwhile; Spotlight takes the keyboard some 0.1 s after it.
    private func endIfElsewhere(_ route: (theirs: pid_t, claudes: pid_t)) {
        DispatchQueue.global(qos: .userInteractive).async { [self] in
            let deadline = Date().addingTimeInterval(Self.elsewhereWait)
            while Date() < deadline {
                if KeyReroute.isElsewhere(LiveDesktop.focusedPID(), theirs: route.theirs, claudes: route.claudes) {
                    return state.withLock { if let now = self.route, now == route { self.route = nil } }
                }
                usleep(10_000)
            }
        }
    }
}
