import CoreGraphics
import Foundation

/// How an input reached its app, least intrusive first.
public enum InputRoute: String, Sendable, Equatable {
    /// An Accessibility press: no pointer movement, no focus change.
    case ax
    /// A menu item pressed through Accessibility for a ⌘-shortcut: no pointer movement, no focus change.
    case axMenu = "ax-menu"
    /// Posted to the app's process alone: the user's pointer and keyboard focus stay put.
    case background = "bg"
    /// Posted to the app's process alone, and nothing visibly changed: it may have landed (a slow action, a copy) or not.
    case unverified = "bg, unverified — no visible change; check the screenshot and click again if needed"
    /// The user's pointer (and focus) borrowed for the input and put back.
    case restore
}

/// Input by the quietest route that works, aimed at Claude's own window (`target`) so the user can keep working in the user's.
///
/// A left click tries an Accessibility press (single clicks), then a click posted to the window under the point, front
/// or not; a scroll tries the post. A post the display doesn't answer within `probe` may still have landed, so a click
/// is never sent twice: it is reported unverified and that app's later clicks borrow the pointer. An unanswered scroll
/// is harmless to repeat, so the same call borrows the pointer for it. Either way that app goes straight to borrowing for
/// the rest of the session.
///
/// Keys and typing go to the target window's app alone while it isn't the frontmost app; a ⌘-shortcut there presses its
/// menu item instead. The target window borrows focus for the moment of the input when its app drops posted events,
/// has no menu item for the shortcut, or has another window focused (the user's, when it is the same app as the user's).
public final class QuietInput: @unchecked Sendable {
    public static let probe: Duration = .milliseconds(250)

    private let lock = NSLock()
    private var ignoresClicks: Set<String> = []
    private var ignoresScrolls: Set<String> = []
    /// Apps whose posted typing never reached their focused field, and apps whose has.
    private var ignoresKeys: Set<String> = []
    private var takesKeys: Set<String> = []
    private var aimed: TargetWindow?

    public init() {}

    /// The window Claude last clicked, scrolled, dragged in, opened or moved.
    public var target: TargetWindow? { lock.withLock { aimed } }

    /// Claude works in `app`'s window from now on.
    func aim(at app: TargetApp, _ desktop: any Desktop) async {
        let displays = (try? await desktop.displays()) ?? []
        lock.withLock { aimed = TargetWindow(app, in: displays) }
    }

    /// The target as it is now (retiled, moved to another display, or another of its app's windows); nil, and
    /// forgotten, once its app is gone.
    func liveTarget(_ desktop: any Desktop) async -> TargetWindow? {
        guard let old = target else { return nil }
        guard let now = await desktop.refresh(old.app) else {
            lock.withLock { if aimed == old { aimed = nil } }
            return nil
        }
        let displays = (try? await desktop.displays()) ?? []
        let fresh = TargetWindow(now, in: displays)
        lock.withLock { if aimed == old { aimed = fresh } }
        return fresh
    }

    /// Claude has no window to work in until it clicks or opens one: keys go to the frontmost app again.
    func forget() {
        lock.withLock { aimed = nil }
    }

    /// Where keys and typing for the target go right now.
    public enum KeyAim: Equatable, Sendable {
        /// No target, or the target is the user's frontmost window: posted as the user would press it.
        case front
        /// The target's app isn't frontmost and the target is its key window: posted to that app alone.
        case background(TargetWindow)
        /// Another window of the target's app has its focus (the user's own, when the app is frontmost): only lending the
        /// target window focus for the moment of the input reaches it.
        case otherWindow(TargetWindow)
    }

    func keyAim(_ desktop: any Desktop) async -> KeyAim {
        guard let target = await liveTarget(desktop) else { return .front }
        let focused = await desktop.focusedWindow(of: target.pid)
        let elsewhere = focused.map { $0 != target.windowID } ?? false
        if elsewhere { return .otherWindow(target) }
        return await desktop.frontmostPID() == target.pid ? .front : .background(target)
    }

    /// Whether events posted to `target`'s app alone are known to vanish: its clicks or typing showed no effect.
    private func dropsPostedKeys(_ target: TargetWindow) -> Bool {
        let key = target.app.key
        return lock.withLock { ignoresKeys.contains(key) || ignoresClicks.contains(key) }
    }

    func click(_ desktop: any Desktop, at point: CGPoint, button: MouseButton, count: Int, display: UInt32,
               log: (String) -> Void) async throws -> InputRoute {
        let app = await desktop.app(at: point)
        if let app { await aim(at: app, desktop) }
        if button == .left {
            if count == 1, await desktop.press(at: point) { return .ax }
            if let app, !lock.withLock({ ignoresClicks.contains(app.key) }) {
                switch try await desktop.backgroundClick(at: point, count: count, in: app, display: display, probe: Self.probe) {
                case .changed: return .background
                case .unchanged:
                    lock.withLock { _ = ignoresClicks.insert(app.key) }
                    log("\(app.key) showed no change after a background click; borrowing the pointer for its clicks this session")
                    return .unverified
                case .skipped: break
                }
            }
        }
        try await desktop.click(at: point, button: button, count: count)
        return .restore
    }

    func scroll(_ desktop: any Desktop, at point: CGPoint, dx: Int, dy: Int, display: UInt32,
                log: (String) -> Void) async throws -> InputRoute {
        let app = await desktop.app(at: point)
        if let app {
            await aim(at: app, desktop)
            if !lock.withLock({ ignoresScrolls.contains(app.key) }) {
                switch try await desktop.backgroundScroll(at: point, dx: dx, dy: dy, in: app, display: display, probe: Self.probe) {
                case .changed: return .background
                case .unchanged:
                    lock.withLock { _ = ignoresScrolls.insert(app.key) }
                    log("\(app.key) ignored a background scroll; borrowing the pointer for it this session")
                case .skipped: break
                }
            }
        }
        try await desktop.scroll(at: point, dx: dx, dy: dy)
        return .restore
    }

    func drag(_ desktop: any Desktop, from start: CGPoint, to end: CGPoint) async throws -> InputRoute {
        if let app = await desktop.app(at: start) { await aim(at: app, desktop) }
        try await desktop.drag(from: start, to: end)
        return .restore
    }

    /// How long background typing gets to show up in its field before it counts as lost.
    public static let typeCheck: Duration = .milliseconds(300)

    /// Posts one chunk of typing where `aim` says. To an app that drops posted events it lends focus instead; typing
    /// posted to any other background app is read back from its focused field (when Accessibility can read it) and, if
    /// the field didn't change, typed again by lending focus, once, with that app lending from then on. A chunk holding
    /// a return is never checked: sending a message can clear its field. nil: posted to the frontmost app.
    func type(_ desktop: any Desktop, _ text: String, aim: KeyAim, log: (String) -> Void) async throws -> InputRoute? {
        switch aim {
        case .front:
            try await desktop.type(text)
            return nil
        case .otherWindow(let target):
            try await desktop.lendFocus(to: target.pid, window: target.windowID, for: .type(text))
            return .restore
        case .background(let target):
            if dropsPostedKeys(target) {
                try await desktop.lendFocus(to: target.pid, window: target.windowID, for: .type(text))
                return .restore
            }
            let key = target.app.key
            let check = !lock.withLock({ takesKeys.contains(key) }) && !text.contains(where: \.isNewline)
            let before = check ? await desktop.focusedValue(of: target.pid) : nil
            guard try await desktop.backgroundType(text, to: target.pid) else {
                try await desktop.type(text)
                return nil
            }
            guard let before else { return .background }
            switch await typingLanded(desktop, in: target.pid, before: before) {
            case true?:
                lock.withLock { _ = takesKeys.insert(key) }
                return .background
            case false?:
                lock.withLock { _ = ignoresKeys.insert(key) }
                log("\(key) ignored background typing; lending it focus for keys this session")
                try await desktop.lendFocus(to: target.pid, window: target.windowID, for: .type(text))
                return .restore
            case nil:
                return .background
            }
        }
    }

    /// Whether the focused field's text moved off `before` within `typeCheck`: nil once it can't be read.
    private func typingLanded(_ desktop: any Desktop, in pid: Int32, before: String) async -> Bool? {
        let deadline = ContinuousClock.now + Self.typeCheck
        while true {
            guard let now = await desktop.focusedValue(of: pid) else { return nil }
            if now != before { return true }
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(30))
        }
    }

    /// A ⌘-shortcut presses the target app's menu item when its key window is the target; any other key is posted to
    /// it alone, unless it drops posted events. Whatever's left lends the target window focus. nil: posted to the
    /// frontmost app, as the user would press it.
    func key(_ desktop: any Desktop, _ combo: KeyCombo) async throws -> InputRoute? {
        let target: TargetWindow
        switch await keyAim(desktop) {
        case .front:
            try await desktop.key(combo)
            return nil
        case .otherWindow(let other):
            target = other
        case .background(let other):
            target = other
            if combo.flags.contains(.maskCommand) {
                if await desktop.pressMenuShortcut(combo, in: target.pid) { return .axMenu }
            } else if !dropsPostedKeys(target), try await desktop.backgroundKey(combo, to: target.pid) {
                return .background
            }
        }
        try await desktop.lendFocus(to: target.pid, window: target.windowID, for: .key(combo))
        return .restore
    }
}

/// Which Accessibility element a click may press instead of clicking: a bounded native control containing the point,
/// never a container or a text field.
public enum AXPress {
    public static let roles: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXMenuItem", "AXMenuBarItem", "AXPopUpButton",
        "AXDisclosureTriangle", "AXTab", "AXIncrementor",
    ]
    /// A label or icon inside a control: its parent is what gets pressed.
    public static let labels: Set<String> = ["AXStaticText", "AXImage"]

    /// Text inputs (by role or subrole): a background click on one also gives it Accessibility focus, so web and Electron
    /// fields take the typing posted to their app afterwards.
    public static let textInputs: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]

    public static func isTextInput(role: String?, subrole: String?) -> Bool {
        [role, subrole].contains { $0.map(textInputs.contains) == true }
    }

    public static func eligible(role: String?, actions: [String], frame: CGRect?, at point: CGPoint) -> Bool {
        guard let role, roles.contains(role), actions.contains("AXPress"), let frame else { return false }
        return frame.width > 0 && frame.height > 0 && frame.width < 600 && frame.height < 200 && frame.contains(point)
    }
}

/// A ⌘-shortcut matched against an app's menu items, as Accessibility describes their key equivalents.
public enum MenuShortcut {
    /// `AXMenuItemCmdModifiers` bits; ⌘ is implied unless `noCommand` is set.
    public static let shift = 1, option = 2, control = 4, noCommand = 8

    /// The `AXMenuItemCmdModifiers` value a menu item shows `flags` with.
    public static func modifiers(_ flags: CGEventFlags) -> Int {
        var bits = flags.contains(.maskCommand) ? 0 : noCommand
        if flags.contains(.maskShift) { bits |= shift }
        if flags.contains(.maskAlternate) { bits |= option }
        if flags.contains(.maskControl) { bits |= control }
        return bits
    }

    /// The character `keyCode` types, lowercased ("s" for 1); nil for keys menus name by virtual key (arrows, return…).
    public static func character(_ keyCode: CGKeyCode) -> String? {
        characters[keyCode]
    }

    private static let characters: [CGKeyCode: String] = Dictionary(
        KeyCombo.keyCodes.filter { $0.key.count == 1 }.map { ($0.value, $0.key) }, uniquingKeysWith: { a, _ in a })

    /// Whether a menu item with this key equivalent runs `combo` (a ⌘-shortcut).
    public static func matches(_ combo: KeyCombo, cmdChar: String?, virtualKey: Int?, modifiers: Int) -> Bool {
        guard combo.flags.contains(.maskCommand), modifiers == self.modifiers(combo.flags) else { return false }
        if let typed = character(combo.keyCode) { return cmdChar?.lowercased() == typed }
        return virtualKey == Int(combo.keyCode)
    }
}

/// Claude's pointer gliding between two points: ease-out over `duration`. Times are seconds on one clock.
public struct CursorGlide: Sendable, Equatable {
    public static let duration: TimeInterval = 0.14
    /// After this long with no new move, the pointer fades away.
    public static let idleFade: TimeInterval = 4

    public let from: CGPoint
    public let to: CGPoint
    public let start: TimeInterval

    public init(from: CGPoint, to: CGPoint, start: TimeInterval) {
        (self.from, self.to, self.start) = (from, to, start)
    }

    public func isDone(at t: TimeInterval) -> Bool { t - start >= Self.duration }

    public func position(at t: TimeInterval) -> CGPoint {
        let progress = min(max((t - start) / Self.duration, 0), 1)
        let eased = 1 - pow(1 - progress, 3)
        return CGPoint(x: from.x + (to.x - from.x) * eased, y: from.y + (to.y - from.y) * eased)
    }
}
