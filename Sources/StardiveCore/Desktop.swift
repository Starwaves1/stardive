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
    /// Waits for the display to stop changing after an action.
    func settle(display: UInt32) async -> Settler.Outcome
    /// The same, counting only changes inside `focus` (global points; nil: the frontmost window), so the user's own work on
    /// the display beside Claude's window never looks like the action still moving.
    func settle(display: UInt32, focus: CGRect?) async -> Settler.Outcome
    /// Changes a window and returns it as read back afterwards.
    func change(window app: String, title: String?, _ change: WindowChange) async throws -> WindowInfo
    /// Borrows the user's pointer for the click and puts it back where the user left it. Works in every app.
    func click(at point: CGPoint, button: MouseButton, count: Int) async throws
    func type(_ text: String) async throws
    func key(_ combo: KeyCombo) async throws
    /// Borrows the user's pointer for the scroll and puts it back.
    func scroll(at point: CGPoint, dx: Int, dy: Int) async throws
    /// Borrows the user's pointer for the drag and puts it back.
    func drag(from start: CGPoint, to end: CGPoint) async throws
    /// Presses the native control (button, checkbox, menu item…) at `point` through Accessibility, leaving the pointer
    /// and focus alone. False when nothing pressable is there.
    func press(at point: CGPoint) async -> Bool
    /// The app whose window is topmost at `point`; nil when Stardive's own windows aside it isn't a normal app window.
    func app(at point: CGPoint) async -> TargetApp?
    /// Posts a left click (`count` 2 for a double-click) to `app`'s window alone, frontmost or not (pointer and focus
    /// untouched), and says whether `display` changed near it within `probe`.
    func backgroundClick(at point: CGPoint, count: Int, in app: TargetApp, display: UInt32, probe: Duration) async throws -> BackgroundOutcome
    /// Posts a scroll to `app` alone (pointer untouched) and says whether `display` changed within `probe`.
    func backgroundScroll(at point: CGPoint, dx: Int, dy: Int, in app: TargetApp, display: UInt32, probe: Duration) async throws -> BackgroundOutcome
    /// Opens (launches or reopens) an app without taking the user's keyboard focus.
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
    /// Posts `combo` to `pid` alone, the user's keyboard focus untouched. False: this desktop can't.
    func backgroundKey(_ combo: KeyCombo, to pid: Int32) async throws -> Bool
    /// Presses `pid`'s enabled menu item whose shortcut is `combo`, through Accessibility. False when none has it.
    func pressMenuShortcut(_ combo: KeyCombo, in pid: Int32) async -> Bool
    /// Lends `pid` keyboard focus (in `window`, when given) for `input`, then gives it back: to the app the user was in, and to
    /// the user's own window when the user was in another window of the same app.
    func lendFocus(to pid: Int32, window: UInt32?, for input: LentInput) async throws
}

/// What a focus loan does while the target window has keyboard focus.
public enum LentInput: Sendable, Equatable {
    case type(String)
    case key(KeyCombo)
}

/// Desktops without quiet routes (fixtures) always borrow the pointer.
extension Desktop {
    public func settle(display: UInt32, focus: CGRect?) async -> Settler.Outcome { await settle(display: display) }
    public func press(at point: CGPoint) async -> Bool { false }
    public func app(at point: CGPoint) async -> TargetApp? { nil }
    public func backgroundClick(at point: CGPoint, count: Int, in app: TargetApp, display: UInt32, probe: Duration) async throws -> BackgroundOutcome {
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
    public func backgroundKey(_ combo: KeyCombo, to pid: Int32) async throws -> Bool { false }
    public func pressMenuShortcut(_ combo: KeyCombo, in pid: Int32) async -> Bool { false }
    public func lendFocus(to pid: Int32, window: UInt32?, for input: LentInput) async throws {
        switch input {
        case .type(let text): try await type(text)
        case .key(let combo): try await key(combo)
        }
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
/// is never cut, then for a gap in the user's typing and clicking, so the loan falls between the user's bursts.
public enum PointerLoan {
    public static let wait: Duration = .milliseconds(1500)
    public static let poll: Duration = .milliseconds(25)
    public static let held = "the user is holding a mouse button; try again in a moment."
    /// The user typed or clicked this recently: the user is mid-burst.
    public static let recent: TimeInterval = 0.35
    /// The longest a loan waits for a gap before going ahead anyway.
    public static let pauseWait: Duration = .milliseconds(1200)

    /// Returns once the user has been idle `recent` seconds (`idle` says for how long the user has), true; false when the user never paused
    /// within `wait` and the loan goes ahead regardless.
    @discardableResult
    public static func awaitPause(within wait: Duration = Self.pauseWait, poll: Duration = Self.poll,
                                  idle: () -> TimeInterval) async throws -> Bool {
        let deadline = ContinuousClock.now + wait
        while idle() < recent {
            guard ContinuousClock.now < deadline else { return false }
            try await Task.sleep(for: poll)
        }
        return true
    }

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

    /// Whether to reactivate `saved`, the app the user was in before the loan: it lost focus, still runs, and isn't Stardive.
    public static func shouldRestore(saved: Int32?, front: Int32?, stardive: Set<Int32>, running: Bool) -> Bool {
        guard let saved, running, !stardive.contains(saved) else { return false }
        return saved != front
    }

    /// An on-screen window as the window list reports it, for telling whether a click left a menu open.
    public struct ListedWindow: Sendable, Equatable {
        public let pid: Int32
        public let layer: Int
        public let alpha: Double
        public let bounds: CGRect

        public init(pid: Int32, layer: Int, alpha: Double = 1, bounds: CGRect) {
            (self.pid, self.layer, self.alpha, self.bounds) = (pid, layer, alpha, bounds)
        }
    }

    /// Whether `pid` shows a menu or pop-up list: a visible window of its own at menu level or above. A click that
    /// opened one keeps focus where it is, since reactivating the user's app would close it before Claude's next click.
    public static func menuOpen(by pid: Int32?, in windows: [ListedWindow]) -> Bool {
        guard let pid else { return false }
        return windows.contains { $0.pid == pid && $0.layer >= menuLayer && $0.alpha > 0 && $0.bounds.width > 1 && $0.bounds.height > 1 }
    }

    /// After asking `saved` to activate: waits up to `wait` for it to hold focus, and if macOS refused the request (an
    /// inactive process can't always activate another app) forces it through `force`. True once it holds focus.
    @discardableResult
    public static func confirm(_ saved: Int32, within wait: Duration = Self.confirmWait, poll: Duration = .milliseconds(25),
                               focused: () -> Int32?, force: () -> Void) async -> Bool {
        let deadline = ContinuousClock.now + wait
        while focused() != saved {
            guard ContinuousClock.now < deadline, !Task.isCancelled else {
                force()
                return focused() == saved
            }
            try? await Task.sleep(for: poll)
        }
        return true
    }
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
