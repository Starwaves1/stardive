import CoreGraphics
import Foundation

public enum MouseButton: String, Sendable, Hashable {
    case left, right, middle
}

public struct Screenshot: Sendable {
    public let jpeg: Data
    public let geometry: ScreenGeometry
    public let signature: FrameSignature?

    public init(jpeg: Data, geometry: ScreenGeometry, signature: FrameSignature? = nil) {
        self.jpeg = jpeg
        self.geometry = geometry
        self.signature = signature
    }

    /// Frames sent to Claude: at most 1024 px wide, JPEG quality 0.6.
    public static let maxWidth = 1024
    public static let quality = 0.6
}

public enum WindowChange: Sendable, Equatable {
    case move(to: DisplayInfo)
    case fullscreen(Bool)
}

/// Eyes and hands. Points are global screen points; the tool layer does the pixel mapping.
public protocol Desktop: Sendable {
    func displays() async throws -> [DisplayInfo]
    /// The display holding the frontmost window, else the pointer's.
    func defaultDisplay() async throws -> DisplayInfo
    func geometry(display: UInt32) async throws -> ScreenGeometry
    func screenshot(display: UInt32) async throws -> Screenshot
    func windows(app: String?) async throws -> [WindowInfo]
    /// Called just before an input on `display`, so its settle can tell what the input changed from what moves by itself.
    func actionWillStart(display: UInt32) async
    /// An input that began at `start` just ended with no `actionWillStart` before it and no settle to follow, so the next
    /// action doesn't take what it changed for animation. Never waits.
    func actionSkippedSettle(since start: Date) async
    /// Waits for the display to stop changing after an action.
    func settle(display: UInt32) async -> Settler.Outcome
    /// The same, counting only changes inside `focus` (global points; nil: the frontmost window), so the user's own work on
    /// the display beside Claude's window never looks like the action still moving.
    func settle(display: UInt32, focus: CGRect?) async -> Settler.Outcome
    /// Waits until the display has changed inside `focus` (as in `settle`) and then gone quiet, for `limit` at most. Without a
    /// change signal it waits all of `limit`.
    func waitForChange(display: UInt32, focus: CGRect?, limit: Duration) async throws -> AdaptiveWaiter.Outcome
    /// Changes a window and returns it as read back afterwards.
    func change(window app: String, title: String?, _ change: WindowChange) async throws -> WindowInfo
    /// Borrows the user's pointer for the click and puts it back where the user left it, activating the clicked window first: an
    /// inactive one may take a click only as "come forward". Works in every app.
    func click(at point: CGPoint, button: MouseButton, count: Int) async throws
    func type(_ text: String) async throws
    func key(_ combo: KeyCombo) async throws
    /// Borrows the user's pointer for the scroll, `dx` and `dy` in points, and puts it back.
    func scroll(at point: CGPoint, dx: Int, dy: Int) async throws
    /// Borrows the user's pointer for the drag and puts it back, activating the window it starts in first, as `click` does.
    func drag(from start: CGPoint, to end: CGPoint) async throws
    /// Presses the native control (button, checkbox, menu item…) at `point` through Accessibility, leaving the pointer
    /// and focus alone. False when nothing pressable is there.
    func press(at point: CGPoint) async -> Bool
    /// The app whose window is topmost at `point`; nil when Stardive's own windows aside it isn't a normal app window.
    func app(at point: CGPoint) async -> TargetApp?
    /// Makes `window` act as its active app's key window while the user's keyboard stays in the app the user is in, so it takes posted
    /// clicks and keys as if it were in front. True once it does (or it really is in front); false when it can't be.
    func wake(_ window: TargetApp) async -> Bool
    /// Posts a click (`count` 2 for a double-click) to `app`'s window alone, frontmost or not (pointer and focus
    /// untouched), and says whether `display` changed near it within `probe`.
    func backgroundClick(at point: CGPoint, button: MouseButton, count: Int, in app: TargetApp, display: UInt32, probe: Duration) async throws -> BackgroundOutcome
    /// Posts a scroll of `dx` and `dy` points to `app` alone (pointer untouched) and says whether `display` changed within `probe`.
    func backgroundScroll(at point: CGPoint, dx: Int, dy: Int, in app: TargetApp, display: UInt32, probe: Duration) async throws -> BackgroundOutcome
    /// Opens (launches or reopens) an app without taking the user's keyboard focus. One with a window on screen is left as it is.
    func openApp(_ name: String) async throws
    /// Opens a URL in its app without taking the user's keyboard focus.
    func openURL(_ url: URL) async throws

    /// The app holding keyboard focus: the user's, unless Claude borrowed it.
    func frontmostPID() async -> Int32?
    /// `window` as it is now: moved or retiled, or another window of its app once it closed. nil once its app is gone.
    func refresh(_ window: TargetApp) async -> TargetApp?
    /// The frontmost window of the running app named `app` (the one titled `title`, when given), waiting briefly for a
    /// cold launch's first window.
    func window(ofApp app: String, title: String?) async -> TargetApp?
    /// The frontmost window of the app that opens `url`, waiting briefly for it.
    func window(forURL url: URL) async -> TargetApp?
    /// `pid`'s key window (its focused one), when it can be read.
    func focusedWindow(of pid: Int32) async -> UInt32?
    /// The text in `pid`'s focused field, when Accessibility can read it; nil when it can't.
    func focusedValue(of pid: Int32) async -> String?
    /// Types `text` into `pid`'s focused field alone, the user's keyboard focus untouched. False: this desktop can't.
    func backgroundType(_ text: String, to pid: Int32) async throws -> Bool
    /// The same into `window`'s app, and says whether that window changed on screen within `probe` of the last character.
    /// `.skipped`: nothing was typed, for want of a change signal.
    func backgroundType(_ text: String, in window: TargetWindow, probe: Duration) async throws -> BackgroundOutcome
    /// Posts `combo` to `pid` alone, the user's keyboard focus untouched. False: this desktop can't.
    func backgroundKey(_ combo: KeyCombo, to pid: Int32) async throws -> Bool
    /// Presses `pid`'s enabled menu item whose shortcut is `combo`, through Accessibility. False when none has it.
    func pressMenuShortcut(_ combo: KeyCombo, in pid: Int32) async -> Bool
    /// Lends `pid` keyboard focus (in `window`, when given) while `body` runs, then gives it back, however `body` ends: to
    /// the app the user was in, and to the user's own window when the user was in another window of the same app. When `body` throws
    /// `FocusLoan.Lost` the user has already moved on, and focus stays where the user put it.
    func lendFocus(to pid: Int32, window: UInt32?, _ body: @Sendable () async throws -> Void) async throws
    /// Gives `window`, another window of the app the user is in, `inputs` while the user's own keys wait (`KeyTurn.take`), then the user's window
    /// has the keyboard again.
    func takeTurn(in window: TargetApp, _ inputs: [TurnInput], between: @escaping @Sendable (Int) async throws -> Void) async throws -> Turn
}

/// Desktops without quiet routes (fixtures) always borrow the pointer.
extension Desktop {
    public func actionWillStart(display: UInt32) async {}
    public func actionSkippedSettle(since start: Date) async {}
    public func settle(display: UInt32, focus: CGRect?) async -> Settler.Outcome { await settle(display: display) }
    public func waitForChange(display: UInt32, focus: CGRect?, limit: Duration) async throws -> AdaptiveWaiter.Outcome {
        try await Task.sleep(for: limit)
        return .unavailable("this desktop has no change signal")
    }
    public func press(at point: CGPoint) async -> Bool { false }
    public func app(at point: CGPoint) async -> TargetApp? { nil }
    public func wake(_ window: TargetApp) async -> Bool { false }
    public func backgroundClick(at point: CGPoint, button: MouseButton, count: Int, in app: TargetApp, display: UInt32, probe: Duration) async throws -> BackgroundOutcome {
        .skipped
    }
    public func backgroundScroll(at point: CGPoint, dx: Int, dy: Int, in app: TargetApp, display: UInt32, probe: Duration) async throws -> BackgroundOutcome {
        .skipped
    }
    public func frontmostPID() async -> Int32? { nil }
    public func refresh(_ window: TargetApp) async -> TargetApp? { window }
    public func window(ofApp app: String, title: String?) async -> TargetApp? { nil }
    public func window(forURL url: URL) async -> TargetApp? { nil }
    public func focusedWindow(of pid: Int32) async -> UInt32? { nil }
    public func focusedValue(of pid: Int32) async -> String? { nil }
    public func backgroundType(_ text: String, to pid: Int32) async throws -> Bool { false }
    public func backgroundType(_ text: String, in window: TargetWindow, probe: Duration) async throws -> BackgroundOutcome { .skipped }
    public func backgroundKey(_ combo: KeyCombo, to pid: Int32) async throws -> Bool { false }
    public func pressMenuShortcut(_ combo: KeyCombo, in pid: Int32) async -> Bool { false }
    public func lendFocus(to pid: Int32, window: UInt32?, _ body: @Sendable () async throws -> Void) async throws { try await body() }
    public func takeTurn(in window: TargetApp, _ inputs: [TurnInput], between: @escaping @Sendable (Int) async throws -> Void) async throws -> Turn {
        Turn(given: 0, end: .refused)
    }
}

/// The app owning the window under a point, and that window (global top-left points).
public struct TargetApp: Sendable, Equatable {
    public let pid: Int32
    public let bundleID: String?
    public let window: UInt32
    public let bounds: CGRect

    public init(pid: Int32, bundleID: String?, window: UInt32, bounds: CGRect) {
        (self.pid, self.bundleID, self.window, self.bounds) = (pid, bundleID, window, bounds)
    }

    /// The same app across its windows; a process without a bundle id by pid.
    public var key: String { bundleID ?? "pid \(pid)" }

    /// Firefox and its forks: an inactive window drops posted clicks and swallows a real one.
    public var isGecko: Bool { hasID(in: ["app.zen-browser.", "org.mozilla."]) }

    /// iPhone Mirroring: posted scrolls never reach the phone, only the real pointer's do.
    public var isPhoneMirror: Bool { bundleID == "com.apple.ScreenContinuity" }

    public var isBrowser: Bool {
        isGecko || hasID(in: ["com.ardia.browser", "com.apple.Safari", "com.google.Chrome", "org.chromium.", "company.thebrowser.", "com.brave.",
                              "com.microsoft.edgemac", "com.vivaldi.", "com.operasoftware.", "com.kagi.", "ai.perplexity.comet"])
    }

    private func hasID(in prefixes: [String]) -> Bool {
        bundleID.map { id in prefixes.contains { id.hasPrefix($0) } } ?? false
    }
}

/// An on-screen window as the window list reports it, front to back.
public struct ListedWindow: Sendable, Equatable {
    public let pid: Int32
    public let number: UInt32
    public let layer: Int
    public let alpha: Double
    public let bounds: CGRect

    public init(pid: Int32, number: UInt32 = 0, layer: Int, alpha: Double = 1, bounds: CGRect) {
        (self.pid, self.number, self.layer, self.alpha, self.bounds) = (pid, number, layer, alpha, bounds)
    }

    /// The normal (layer 0) window that input at `point` belongs to, in `windows` front to back; nil when a menu or pop-up
    /// is on top there. Stardive's own windows and see-through ones don't count. Nor do windows between those layers,
    /// since a window manager may keep an invisible one over the whole display (Magnet does, at layer 25), unless
    /// `hit`, the app Accessibility finds at the point, owns one: that is the Dock or a floating panel, and only the
    /// real pointer reaches it.
    public static func target(at point: CGPoint, in windows: [ListedWindow], stardive: Set<Int32>, hit: () -> Int32?) -> ListedWindow? {
        var overlays: Set<Int32> = []
        for window in windows where window.bounds.contains(point) && window.alpha > 0.01 && !stardive.contains(window.pid) {
            if window.layer >= FocusLoan.menuLayer { return nil }
            if window.layer > 0 { overlays.insert(window.pid) }
            guard window.layer == 0 else { continue }
            if !overlays.isEmpty, let owner = hit(), overlays.contains(owner) { return nil }
            return window
        }
        return nil
    }

    /// The window that keys for `window` of `pid`'s app go to, in `windows` front to back: itself, else the next one behind
    /// it, else (once it is gone) the app's front one. Only a window in `raisable` (those Accessibility lists) can be given
    /// focus: a sheet isn't, and its window is right behind it; nor is a full-screen window's hidden title strip. With none
    /// of those, any will do.
    public static func current(_ window: UInt32, of pid: Int32, raisable: Set<UInt32>, in windows: [ListedWindow]) -> ListedWindow? {
        let own = windows.filter { $0.pid == pid && $0.layer == 0 && $0.bounds.width > 1 && $0.bounds.height > 1 }
        let usable = own.filter { raisable.contains($0.number) }
        if usable.isEmpty { return own.first { $0.number == window } ?? own.first }
        return own.drop { $0.number != window }.first { raisable.contains($0.number) } ?? usable.first
    }
}

/// The window Claude works in: where its keys go, which display it looks at by default, and the only part of that
/// display whose changes its settle counts. the user keeps the user's own window, keyboard and pointer on the other display.
public struct TargetWindow: Sendable, Equatable {
    public var pid: Int32
    public var windowID: UInt32
    public var bundleID: String?
    public var displayID: UInt32?
    /// Global top-left points.
    public var bounds: CGRect

    public init(pid: Int32, windowID: UInt32, bundleID: String?, displayID: UInt32?, bounds: CGRect) {
        (self.pid, self.windowID, self.bundleID, self.displayID, self.bounds) = (pid, windowID, bundleID, displayID, bounds)
    }

    /// `app`'s window, on the display holding most of it.
    public init(_ app: TargetApp, in displays: [DisplayInfo]) {
        self.init(pid: app.pid, windowID: app.window, bundleID: app.bundleID,
                  displayID: DisplayChoice.holding(app.bounds, in: displays)?.id, bounds: app.bounds)
    }

    public var app: TargetApp { TargetApp(pid: pid, bundleID: bundleID, window: windowID, bounds: bounds) }
}

/// What a background post did.
public enum BackgroundOutcome: Sendable, Equatable {
    case changed
    /// Posted, and the display didn't change: the app ignored it.
    case unchanged
    /// Not posted: no change signal to check it by, or the click would only wake a background app's window.
    case skipped
}

public struct DesktopError: Error, CustomStringConvertible {
    public let description: String
    public init(_ description: String) { self.description = description }
}

/// Borrowing the user's pointer or keyboard focus waits while the user physically holds a mouse button, so the user's own drag or selection
/// is never cut, then for a gap in the user's typing and mouse use, so the loan falls between the user's bursts.
public enum PointerLoan {
    public static let wait: Duration = .milliseconds(1500)
    public static let poll: Duration = .milliseconds(25)
    public static let held = "the user is holding a mouse button; try again in a moment."
    /// The user typed, clicked, scrolled or moved the mouse this recently: the user is mid-burst.
    public static let recent: TimeInterval = 0.35
    /// The longest a loan waits for a gap, as long as input waits while the user talks.
    public static let pauseWait: Duration = .seconds(10)
    public static let busy = "the user is using the user's mouse or keyboard, so nothing was sent; try again in a moment."

    /// Returns once the user has been idle `recent` seconds (`idle` says for how long the user has); throws when the user never paused within
    /// `wait`, since a loan then would put the user's keystrokes in Claude's window.
    ///
    /// `idle` must leave out Stardive's own input: see `idle(last:own:)`.
    public static func awaitPause(within wait: Duration = Self.pauseWait, poll: Duration = Self.poll,
                                  idle: () -> TimeInterval) async throws {
        let deadline = ContinuousClock.now + wait
        while idle() < recent {
            guard ContinuousClock.now < deadline else { throw DesktopError(busy) }
            try await Task.sleep(for: poll)
        }
    }

    /// How long the user has been idle, given the seconds since the last event of a kind and since Stardive last posted one: the
    /// system counts both alike, so a last event that is Stardive's own says nothing about the user.
    public static func idle(last: TimeInterval, own: TimeInterval?) -> TimeInterval {
        guard let own, abs(last - own) <= ownTolerance else { return last }
        return .infinity
    }

    /// How far apart posting an event and the system noting it can be.
    static let ownTolerance: TimeInterval = 0.03

    /// Returns once no button is held; throws if one still is after `wait`.
    public static func awaitRelease(within wait: Duration = Self.wait, poll: Duration = Self.poll,
                                    held isHeld: () -> Bool) async throws {
        let deadline = ContinuousClock.now + wait
        while isHeld() {
            guard ContinuousClock.now < deadline else { throw DesktopError(held) }
            try await Task.sleep(for: poll)
        }
    }
}

/// Handing keyboard focus back after a loan.
public enum FocusLoan {
    /// The lowest window layer a menu, context menu or pop-up list opens at (`kCGPopUpMenuWindowLevel`).
    public static let menuLayer = 101
    /// How long a reactivation gets to take before Accessibility forces it.
    public static let confirmWait: Duration = .milliseconds(250)

    /// Thrown by a loan's body when the user took focus back before it was done, with `done` chunks typed.
    public struct Lost: Error, Equatable {
        public let done: Int
        public init(done: Int) { self.done = done }
    }

    /// Whether to reactivate `saved`, the app the user was in before the loan: it lost focus, still runs, and isn't Stardive.
    /// Stardive's own panel taking focus meanwhile is catching the user's words, so it keeps it.
    public static func shouldRestore(saved: Int32?, front: Int32?, stardive: Set<Int32>, running: Bool) -> Bool {
        guard let saved, running, !stardive.contains(saved), front.map(stardive.contains) != true else { return false }
        return saved != front
    }

    public enum Taken: Sendable, Equatable {
        case focused
        /// The app never took focus.
        case refused
        /// The app has focus, but in another window that `window` couldn't replace.
        case otherWindow
    }

    /// How long an app or window gets to take focus (an activation takes 6–40 ms), once asked and once more when forced.
    public static let takeWait: Duration = .milliseconds(150)

    /// Gives `pid` focus, and its `window` when another of its windows has it, returning only once it has taken: input
    /// posted sooner still goes to an inactive window. Does nothing when it already has focus.
    public static func take(_ pid: Int32, window: UInt32?, within wait: Duration = Self.takeWait, poll: Duration = .milliseconds(5),
                            _ system: some FocusSystem) async -> Taken {
        if !system.hasFocus(pid) {
            system.activate(pid)
            guard await confirm(pid, within: wait, poll: poll, focused: { system.hasFocus(pid) ? pid : nil },
                                force: { system.forceFrontmost(pid) })
            else { return .refused }
        }
        guard let window, system.keyWindow(of: pid) != window else { return .focused }
        guard system.raise(window, of: pid) else { return .otherWindow }
        return await holds(within: wait, poll: poll) { system.keyWindow(of: pid) == window } ? .focused : .otherWindow
    }

    /// Whether `pid` shows a menu or pop-up list: a visible window of its own at menu level or above. A click that
    /// opened one keeps focus where it is, since reactivating the user's app would close it before Claude's next click.
    public static func menuOpen(by pid: Int32?, in windows: [ListedWindow]) -> Bool {
        guard let pid else { return false }
        return windows.contains { $0.pid == pid && $0.layer >= menuLayer && $0.alpha > 0 && $0.bounds.width > 1 && $0.bounds.height > 1 }
    }

    /// After asking `saved` to activate: waits up to `wait` for it to hold focus, and if macOS refused the request (an
    /// inactive process can't always activate another app) forces it through `force` and waits as long again. True once
    /// it holds focus.
    @discardableResult
    public static func confirm(_ saved: Int32, within wait: Duration = Self.confirmWait, poll: Duration = .milliseconds(25),
                               focused: () -> Int32?, force: () -> Void) async -> Bool {
        if await holds(within: wait, poll: poll, { focused() == saved }) { return true }
        force()
        return await holds(within: wait, poll: poll) { focused() == saved }
    }

    /// How long after `open -g` the app it opened may still come forward by itself.
    public static let openingWatch: Duration = .milliseconds(800)
    public static let openingPoll: Duration = .milliseconds(40)

    /// Watches an app `open -g` was just asked for until `done` (given the time so far): it may come forward by itself, and
    /// then `giveBack` returns focus to `saved`, the app the user was in. Once only, since a second time would be the user; and only
    /// from the app opened, so any other app the user switches to meanwhile keeps focus. Returns how much of `watch` is left for
    /// `OpeningGuard`: none once focus was given back.
    @discardableResult
    public static func watchOpening(from saved: Int32?, for watch: Duration = Self.openingWatch, poll: Duration = Self.openingPoll,
                                    focused: () -> Int32?, isOpened: (Int32) -> Bool, giveBack: () async -> Void,
                                    done: (Duration) async -> Bool) async throws -> Duration {
        let start = ContinuousClock.now
        var gaveBack = false
        while true {
            if !gaveBack, isTaken(from: saved, by: focused(), isOpened) {
                await giveBack()
                gaveBack = true
            }
            let elapsed = ContinuousClock.now - start
            if await done(elapsed) { return gaveBack ? .zero : max(.zero, watch - elapsed) }
            try await Task.sleep(for: poll)
        }
    }

    /// Whether the app being opened, and not one the user switched to, took focus from `saved`.
    static func isTaken(from saved: Int32?, by front: Int32?, _ isOpened: (Int32) -> Bool) -> Bool {
        front.map { $0 != saved && isOpened($0) } ?? false
    }

    /// Polls `done` until it is true, at most `wait`; a cancelled task gets one look.
    public static func holds(within wait: Duration, poll: Duration, clock: some Clock<Duration> = ContinuousClock(),
                             _ done: () -> Bool) async -> Bool {
        let deadline = clock.now.advanced(by: wait)
        while !done() {
            guard clock.now < deadline, !Task.isCancelled else { return false }
            try? await clock.sleep(for: poll)
        }
        return true
    }
}

/// Opens apps and links for Claude and answers once their window shows. An app may come forward later than that, so the rest of
/// `FocusLoan.openingWatch` goes on in the background. Whatever moves focus on purpose stops that first, or the guard would take
/// focus away from it.
public actor OpeningGuard {
    private var rest: Task<Void, Never>?

    public init() {}

    /// Runs `open`, then `FocusLoan.watchOpening` until `done`, then what is left of the watch in the background. `end` runs exactly
    /// once, when the last of that is over, however it ends.
    public func watch(from saved: Int32?, for watch: Duration = FocusLoan.openingWatch, poll: Duration = FocusLoan.openingPoll,
                      focused: @escaping @Sendable () -> Int32?, isOpened: @escaping @Sendable (Int32) -> Bool,
                      giveBack: @escaping @Sendable () async -> Void,
                      open: @Sendable () throws -> Void, until done: @Sendable (Duration) async -> Bool,
                      end: @escaping @Sendable () -> Void) async throws {
        let left: Duration
        do {
            try open()
            left = try await FocusLoan.watchOpening(from: saved, for: watch, poll: poll, focused: focused, isOpened: isOpened,
                                                    giveBack: giveBack, done: done)
        } catch {
            end()
            throw error
        }
        guard left > .zero else { return end() }
        let before = rest
        before?.cancel()
        rest = Task {
            defer { end() }
            await before?.value
            // Stopped, it takes one last look: focus lost since the look before would never go back.
            guard await FocusLoan.holds(within: left, poll: poll, { FocusLoan.isTaken(from: saved, by: focused(), isOpened) }) else { return }
            // In a task of its own: cut short by the stop, focus could still be on its way back when the next loan begins.
            await Task { await giveBack() }.value
        }
    }

    /// Ends the background watch now. Once this returns, its `end` has run and it never moves focus again.
    public func stop() async {
        rest?.cancel()
        await rest?.value
    }

    /// Waits for the background watch to run its course, for a process about to exit.
    public func finish() async { await rest?.value }
}

/// The frontmost window of the app a link opens in, as the window list has it.
public struct LinkWindow: Sendable, Equatable {
    public let number: UInt32
    public let title: String?

    public init(number: UInt32, title: String?) { (self.number, self.title) = (number, title) }

    /// Whether the link opened: a browser that was already on screen shows a new window or title. One that shows neither (the
    /// same page again) is taken to have after `FocusLoan.openingWatch`; sooner, the page before the link would pass for it.
    public static func shows(_ now: LinkWindow?, before: LinkWindow?, after elapsed: Duration) -> Bool {
        now != nil && (now != before || elapsed >= FocusLoan.openingWatch)
    }
}

/// The system calls that move keyboard focus.
public protocol FocusSystem {
    /// Whether the system gives `pid` keyboard focus and the app itself knows it: it can hear up to 30 ms later, and until
    /// then still takes a click as one that activates it.
    func hasFocus(_ pid: Int32) -> Bool
    func keyWindow(of pid: Int32) -> UInt32?
    /// Asks `pid`'s app to come forward; macOS may ignore it.
    func activate(_ pid: Int32)
    /// Brings it forward through Accessibility.
    func forceFrontmost(_ pid: Int32)
    /// Makes `window` its app's key window. False when it can't be found.
    func raise(_ window: UInt32, of pid: Int32) -> Bool
}

/// Which mouse buttons to let go of after Stardive stops: always left unless the user is physically holding it (a crash mid-drag
/// leaves it down where the system's state can't show it), and any other button only Stardive's events hold.
public enum HeldInput {
    public static func release(physical: Set<MouseButton>, synthetic: Set<MouseButton>) -> [MouseButton] {
        [MouseButton.left, .right, .middle].filter { button in
            !physical.contains(button) && (button == .left || synthetic.contains(button))
        }
    }
}
