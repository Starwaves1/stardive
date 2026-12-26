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
    case unverified = "bg, unverified — no visible change; check the screenshot and click again with foreground: true if nothing happened"
    /// A scroll posted to the app's process alone that moved nothing: most often there is no further to go.
    case unverifiedScroll = "bg, nothing moved — it may already be at the end; if not, retry with foreground: true"
    /// Typing posted to the app's process alone that neither its field nor its window showed.
    case unverifiedTyping = "bg, unverified — no visible change; check the screenshot and retry with foreground: true if nothing appeared"
    /// Given to another window of the app the user is in while the user's own keys waited (`KeyTurn`).
    case turn = "bg, between the user's keys"
    /// The user's pointer (or focus) borrowed for the input and put back.
    case restore
}

/// Input by the quietest route that works, aimed at Claude's own window (`target`) so the user can keep working in the user's.
///
/// A left click tries an Accessibility press (single clicks), then a click posted to the window under the point, front
/// or not; a scroll tries the post. A post the display doesn't answer within `probe` may still have landed, so a click
/// is never sent twice: it is reported unverified, and Claude decides whether to retry that one with `foreground`. Its
/// app's later clicks stay quiet, since a click that changes nothing visible says little about the next. So with scrolls.
///
/// Before clicks and keys the window is woken (`Desktop.wake`): it acts as the active app's key window while the user's keyboard
/// stays where it is. Awake, every app tried takes posted clicks, typing and shortcuts. The rest is for one that won't
/// wake: Gecko browsers then drop every posted click, so theirs skip the post.
///
/// When the user is in another window of the same app, Claude's takes turns with the user's (`KeyTurn`) for left and middle clicks, typing
/// and keys. What opens a menu, an address bar or another window there, and whatever a turn couldn't be confirmed for, borrows as below.
///
/// Keys and typing go to the target window's app alone while it isn't the frontmost app; a ⌘-shortcut there presses its
/// menu item instead. Asleep, the target window borrows focus for the moment of the input when its app drops posted events,
/// has no menu item for the shortcut, or has another window focused, and for a field a shortcut just opened there (`OpenedField`).
///
/// `foreground` skips every quiet route and borrows: Claude's way out when quiet input didn't take effect.
public final class QuietInput: @unchecked Sendable {
    public static let probe: Duration = .milliseconds(250)

    /// How long input waits for each thing. Tests pass their own.
    public struct Timing: Sendable {
        var probe = QuietInput.probe
        var typeProbe = QuietInput.typeProbe
        var fieldSettle = QuietInput.fieldSettle
        var sheetWait = QuietInput.sheetWait
        var windowWait = QuietInput.windowWait
        var followPoll: Duration = .milliseconds(20)

        public init() {}
    }

    private let timing: Timing
    private let lock = NSLock()
    /// Apps that showed no sign of typing posted to them, and apps that did.
    private var ignoresKeys: Set<String> = []
    private var takesKeys: Set<String> = []
    /// Windows that have held focus since Claude began working in them.
    private var heldFocus: Set<UInt32> = []
    private var aimed: TargetWindow?
    private var opened: (field: OpenedField, pid: Int32)?

    /// A field a shortcut opened that input posted to its inactive app doesn't reliably reach.
    private enum OpenedField {
        /// Gecko's address bar after ⌘L. By the time typing comes its text may no longer be selected, and the new URL would
        /// go after the old one. Only the very next typing is meant for it.
        case addressBar
        /// Finder's Go to Folder sheet, which drops typing while Finder is inactive. Open until return or esc.
        case goToFolder

        init?(_ combo: KeyCombo, in app: TargetApp) {
            if app.isGecko, combo == Self.openLocation { self = .addressBar }
            else if app.bundleID == "com.apple.finder", combo == .goToFolder { self = .goToFolder }
            else { return nil }
        }

        static let openLocation = KeyCombo(keyCode: KeyCombo.keyCodes["l"]!, flags: .maskCommand)
    }

    public init(timing: Timing = Timing()) { self.timing = timing }

    /// The window Claude last clicked, scrolled, dragged in, opened or moved.
    public var target: TargetWindow? { lock.withLock { aimed } }

    /// Claude works in `app`'s window from now on: for a sheet the window it hangs from, which is still there once it closes.
    func aim(at app: TargetApp, _ desktop: any Desktop) async {
        let app = await desktop.refresh(app) ?? app
        let displays = (try? await desktop.displays()) ?? []
        lock.withLock {
            aimed = TargetWindow(app, in: displays)
            if opened?.field == .addressBar || opened?.pid != app.pid { opened = nil }
        }
    }

    /// The field a shortcut left open in `pid`'s app.
    private func openedField(in pid: Int32?) -> OpenedField? {
        lock.withLock { opened?.pid == pid ? opened?.field : nil }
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
        lock.withLock { (aimed, opened) = (nil, nil) }
    }

    /// Where keys and typing for the target go right now.
    public enum KeyAim: Equatable, Sendable {
        /// No target, or the target is the user's frontmost window: posted as the user would press it.
        case front
        /// The target's app isn't frontmost and the target is its key window: posted to that app alone.
        case background(TargetWindow)
        /// The target's app isn't frontmost, but its window is awake: posted to that app alone, and it takes everything.
        case awake(TargetWindow)
        /// Another window of the target's app has its focus: only lending the target window focus for the moment of the
        /// input reaches it.
        case otherWindow(TargetWindow)
        /// The user is in another window of the target's app: the two windows take turns.
        case besideHim(TargetWindow)
    }

    func keyAim(_ desktop: any Desktop) async -> KeyAim {
        guard let target = await liveTarget(desktop) else { return .front }
        let inFront = await desktop.frontmostPID() == target.pid
        if !inFront, await desktop.wake(target.app) { return .awake(target) }
        let focused = await desktop.focusedWindow(of: target.pid)
        let elsewhere = focused.map { $0 != target.windowID } ?? false
        if elsewhere { return inFront ? .besideHim(target) : .otherWindow(target) }
        return inFront ? .front : .background(target)
    }

    /// Whether keys posted to `target`'s app alone are known to vanish: its typing showed no effect.
    private func dropsPostedKeys(_ target: TargetWindow) -> Bool {
        lock.withLock { ignoresKeys.contains(target.app.key) }
    }

    func click(_ desktop: any Desktop, at point: CGPoint, button: MouseButton, count: Int, display: UInt32,
               foreground: Bool = false, log: (String) -> Void) async throws -> InputRoute {
        let app = await desktop.app(at: point)
        if let app { await aim(at: app, desktop) }
        if !foreground {
            if button == .left, count == 1, await desktop.press(at: point) { return .ax }
        }
        // A right-click's menu would hold up the whole app, the user's window too.
        if app != nil, button != .right, case .besideHim(let target) = await keyAim(desktop) {
            if !foreground, try await takeTurn(desktop, in: target, [.click(point, button, count: count)]).given == 1 { return .turn }
            // Posted, it would take the keyboard from the user's window for good.
            try await lend(desktop, to: target) { try await desktop.click(at: point, button: button, count: count) }
            return .restore
        }
        if !foreground {
            if let app, await takesPostedClicks(app, button, desktop) {
                switch try await desktop.backgroundClick(at: point, button: button, count: count, in: app, display: display, probe: timing.probe) {
                case .changed: return .background
                case .unchanged:
                    log("\(app.key) showed no change after a background click")
                    return .unverified
                case .skipped: break
                }
            }
        }
        try await desktop.click(at: point, button: button, count: count)
        if let app { lock.withLock { _ = heldFocus.insert(app.window) } }
        return .restore
    }

    /// Awake, a window takes any click. Asleep, only a left one, and none in Gecko.
    private func takesPostedClicks(_ app: TargetApp, _ button: MouseButton, _ desktop: any Desktop) async -> Bool {
        if await desktop.wake(app) { return true }
        return button == .left && !app.isGecko
    }

    /// Gives `target` a turn. A Gecko window that hasn't held focus yet would take the first click as only that, so it is
    /// given an empty turn first.
    private func takeTurn(_ desktop: any Desktop, in target: TargetWindow, _ inputs: [TurnInput],
                          between: @escaping @Sendable (Int) async throws -> Void = { _ in }) async throws -> Turn {
        if target.app.isGecko, !lock.withLock({ heldFocus.contains(target.windowID) }) {
            let first = try await desktop.takeTurn(in: target.app, [], between: { _ in })
            guard first.end == .done else { return first }
        }
        let turn = try await desktop.takeTurn(in: target.app, inputs, between: between)
        if turn.given > 0 { lock.withLock { _ = heldFocus.insert(target.windowID) } }
        return turn
    }

    /// Lends `target` focus for `body`. A Gecko window's first activation ends with the page taking focus from whatever
    /// `body` opened (the address bar), however long it waits; so one that hasn't held focus yet is activated and handed
    /// back once first.
    private func lend(_ desktop: any Desktop, to target: TargetWindow, _ body: @Sendable () async throws -> Void) async throws {
        if target.app.isGecko, !lock.withLock({ heldFocus.contains(target.windowID) }) {
            try await desktop.lendFocus(to: target.pid, window: target.windowID) {}
        }
        lock.withLock { _ = heldFocus.insert(target.windowID) }
        try await desktop.lendFocus(to: target.pid, window: target.windowID, body)
    }

    func scroll(_ desktop: any Desktop, at point: CGPoint, dx: Int, dy: Int, display: UInt32,
                foreground: Bool = false) async throws -> InputRoute {
        let app = await desktop.app(at: point)
        if let app {
            await aim(at: app, desktop)
            if !foreground, !app.isPhoneMirror {
                switch try await desktop.backgroundScroll(at: point, dx: dx, dy: dy, in: app, display: display, probe: timing.probe) {
                case .changed: return .background
                case .unchanged: return .unverifiedScroll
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

    /// How long the target window gets to change after the first chunk of background typing.
    public static let typeProbe: Duration = .milliseconds(200)
    /// Characters typed between looks at whether the user started talking: about 100 ms at LiveDesktop's 8 ms a character.
    static let typeChunk = 12

    /// Types `text` where `aim` says, in chunks, calling `between` (with the characters typed so far) before each one but
    /// the first; what it throws stops the typing. An app that drops posted events, or `foreground`, gets one focus loan
    /// around the whole text. Any other background app has it posted to it alone, and its first chunk this session is
    /// checked: an app that shows no sign of it gets no more of the text, is reported unverified, and has focus lent from
    /// then on. Nothing is ever typed twice, since Accessibility and the screen can both miss text that did land.
    /// Text for a field a shortcut just opened gets a loan too.
    func type(_ desktop: any Desktop, _ text: String, aim: KeyAim, foreground: Bool = false,
              between: @escaping @Sendable (Int) async throws -> Void, log: (String) -> Void) async throws -> Typed {
        let field = openedField(in: target?.pid)
        if aim == .front { leaveAddressBar() }
        let typed = try await type(desktop, text, into: field, aim: aim, foreground: foreground, between: between, log: log)
        if text.contains(where: \.isNewline) { lock.withLock { opened = nil } }
        return typed
    }

    /// Its text is being replaced: selecting it again would replace what Claude typed.
    private func leaveAddressBar() {
        lock.withLock { if opened?.field == .addressBar { opened = nil } }
    }

    private func type(_ desktop: any Desktop, _ text: String, into field: OpenedField?, aim: KeyAim, foreground: Bool,
                      between: @escaping @Sendable (Int) async throws -> Void, log: (String) -> Void) async throws -> Typed {
        let chunks = Self.chunks(text)
        switch aim {
        case .front:
            for (i, chunk) in chunks.enumerated() {
                if i > 0 { try await between(i * Self.typeChunk) }
                try await desktop.type(chunk)
            }
            return Typed(route: nil, count: text.count)
        case .awake(let target) where !foreground && !dropsPostedKeys(target):
            leaveAddressBar()
            return try await typeInBackground(desktop, chunks, to: target, between: between, log: log)
        case .background(let target) where !foreground && field == nil && !dropsPostedKeys(target):
            return try await typeInBackground(desktop, chunks, to: target, between: between, log: log)
        case .background(let target) where !foreground && field == .addressBar && !dropsPostedKeys(target) && text.last?.isNewline == true:
            // Zen comes forward by itself once it navigates, after a loan would have ended: a posted return watches for that.
            try await typeOnLoan(desktop, Self.chunks(String(text.dropLast())), into: field, to: target, between: between)
            try await between(text.count - 1)
            _ = try await desktop.backgroundType("\n", to: target.pid)
            return Typed(route: .restore, count: text.count)
        case .besideHim(let target) where !foreground && field == nil && !dropsPostedKeys(target):
            return try await typeInTurns(desktop, text, to: target, between: between, log: log)
        case .background(let target), .awake(let target), .otherWindow(let target), .besideHim(let target):
            try await typeOnLoan(desktop, chunks, into: field, to: target, between: between)
            return Typed(route: .restore, count: text.count)
        }
    }

    /// What `type` did: `count` characters sent, by `route` (nil: posted to the frontmost app).
    struct Typed: Equatable {
        let route: InputRoute?
        let count: Int
    }

    static func chunks(_ text: String) -> [String] {
        let characters = Array(text)
        return stride(from: 0, to: characters.count, by: typeChunk).map {
            String(characters[$0..<min($0 + typeChunk, characters.count)])
        }
    }

    /// `text` as a turn gives it, each input with the characters typed once it is given. A return stands alone: what it does to
    /// the field says nothing about the characters around it.
    static func turnInputs(_ text: String) -> [(input: TurnInput, typed: Int)] {
        var inputs: [(input: TurnInput, typed: Int)] = [], chunk = ""
        func flush(_ typed: Int) {
            if !chunk.isEmpty { inputs.append((.text(chunk), typed)) }
            chunk = ""
        }
        for (i, character) in text.enumerated() {
            if character.isNewline {
                flush(i)
                inputs.append((.key(KeyCombo(keyCode: KeyCombo.keyCodes["return"]!)), i + 1))
            } else {
                chunk.append(character)
                if chunk.count == KeyTurn.chunk { flush(i + 1) }
            }
        }
        flush(text.count)
        return inputs
    }

    /// Types `text` in as many turns as it takes beside the user's own typing. What a turn couldn't be confirmed for goes on a loan. An
    /// app that shows no sign of the typing gets no more of it, as in `typeInBackground`.
    private func typeInTurns(_ desktop: any Desktop, _ text: String, to target: TargetWindow,
                             between: @escaping @Sendable (Int) async throws -> Void, log: (String) -> Void) async throws -> Typed {
        let inputs = Self.turnInputs(text)
        var next = 0, typed = 0
        while next < inputs.count {
            if typed > 0 { try await between(typed) }
            let first = next
            let turn = try await takeTurn(desktop, in: target, inputs[first...].map(\.input)) { try await between(inputs[first + $0 - 1].typed) }
            next += turn.given
            typed = next == 0 ? 0 : inputs[next - 1].typed
            switch turn.end {
            case .done, .interrupted: continue
            case .ignored:
                lock.withLock { _ = ignoresKeys.insert(target.app.key) }
                log("\(target.app.key) showed no change after typing in a turn; lending it focus for keys this session")
                return Typed(route: .unverifiedTyping, count: typed)
            case .refused where next < inputs.count:
                try await typeOnLoan(desktop, Self.chunks(String(text.dropFirst(typed))), after: typed, into: nil, to: target, between: between)
                return Typed(route: .restore, count: text.count)
            case .refused: continue
            }
        }
        return Typed(route: .turn, count: text.count)
    }

    private func typeInBackground(_ desktop: any Desktop, _ chunks: [String], to target: TargetWindow,
                                  between: @Sendable (Int) async throws -> Void, log: (String) -> Void) async throws -> Typed {
        let key = target.app.key
        var route = InputRoute.background
        for (i, chunk) in chunks.enumerated() {
            if i > 0 { try await between(i * Self.typeChunk) }
            guard i == 0, !lock.withLock({ takesKeys.contains(key) }) else {
                _ = try await desktop.backgroundType(chunk, to: target.pid)
                continue
            }
            switch try await typeChecked(desktop, chunk, to: target) {
            case .changed:
                lock.withLock { _ = takesKeys.insert(key) }
            case .unchanged:
                lock.withLock { _ = ignoresKeys.insert(key) }
                log("\(key) showed no change after background typing; lending it focus for keys this session")
                return Typed(route: .unverifiedTyping, count: chunk.count)
            case .skipped:
                route = .unverifiedTyping
            }
        }
        return Typed(route: route, count: chunks.reduce(0) { $0 + $1.count })
    }

    /// Types `chunk` in the background and says whether its field's text or its window on screen changed. `.skipped`: typed,
    /// with nothing to tell by.
    private func typeChecked(_ desktop: any Desktop, _ chunk: String, to target: TargetWindow) async throws -> BackgroundOutcome {
        let before = await desktop.focusedValue(of: target.pid)
        let seen = try await desktop.backgroundType(chunk, in: target, probe: timing.typeProbe)
        if seen == .changed { return .changed }
        if seen == .skipped {
            _ = try await desktop.backgroundType(chunk, to: target.pid)
            guard before != nil else { return .skipped }
            try await Task.sleep(for: timing.typeProbe)
        }
        // The focused element can be stale (Zen's is, once inactive), so only a change says anything on its own.
        guard let before, let now = await desktop.focusedValue(of: target.pid) else { return seen }
        return now == before ? .unchanged : .changed
    }

    /// One focus loan for all of `chunks`. If the user takes focus back midway, the rest waits for another loan: typing on would
    /// go into the user's window. When that loan fails, the error says how much is already there, so it isn't typed again.
    /// The first loan gets `field` ready before anything is typed. `done` characters came before `chunks`.
    private func typeOnLoan(_ desktop: any Desktop, _ chunks: [String], after done: Int = 0, into field: OpenedField?, to target: TargetWindow,
                            between: @Sendable (Int) async throws -> Void) async throws {
        var next = 0
        while next < chunks.count {
            let first = next
            do {
                try await lend(desktop, to: target) {
                    if first == 0, let field { try await self.ready(desktop, field, in: target) }
                    for i in first..<chunks.count {
                        if done + i > 0 { try await between(done + i * Self.typeChunk) }
                        if i > first, await !Self.hasFocus(target, desktop) { throw FocusLoan.Lost(done: i) }
                        try await desktop.type(chunks[i])
                    }
                }
                return
            } catch let lost as FocusLoan.Lost {
                next = lost.done
            } catch let error as DesktopError where done + next > 0 {
                throw DesktopError("Typed \(done + next * Self.typeChunk) characters, then lost focus. \(error)")
            }
        }
    }

    /// How long an opened field gets to take its window's focus, once its app has it.
    static let fieldSettle: Duration = .milliseconds(50)

    /// Inside a loan: pressing ⌘L again selects the address bar's text (it never closes it), whatever deselected it.
    private func ready(_ desktop: any Desktop, _ field: OpenedField, in target: TargetWindow) async throws {
        if field == .addressBar {
            try await Self.pressMenuOrKey(desktop, OpenedField.openLocation, in: target)
            leaveAddressBar()
        }
        try await Task.sleep(for: timing.fieldSettle)
    }

    private static func pressMenuOrKey(_ desktop: any Desktop, _ combo: KeyCombo, in target: TargetWindow) async throws {
        if await !desktop.pressMenuShortcut(combo, in: target.pid) { try await desktop.key(combo) }
    }

    private static func hasFocus(_ target: TargetWindow, _ desktop: any Desktop) async -> Bool {
        guard await desktop.frontmostPID() == target.pid else { return false }
        return await desktop.focusedWindow(of: target.pid).map { $0 == target.windowID } ?? true
    }

    /// A ⌘-shortcut presses the target app's menu item when its key window is the target; any other key is posted to
    /// it alone, unless it drops posted events. Whatever's left, and everything with `foreground`, lends the target window
    /// focus. A browser's ⌘T and ⌘L get a loan around the menu item: in an inactive window the address bar opens without
    /// taking its window's focus, and what is typed next goes to the page. So does Finder's ⌘⇧G, and every key while its
    /// sheet is open. nil: posted to the frontmost app, as the user would press it. A window the key gave focus to becomes the target.
    func key(_ desktop: any Desktop, _ combo: KeyCombo, foreground: Bool = false) async throws -> InputRoute? {
        let aim = await keyAim(desktop)
        guard let worked = target else {
            try await desktop.key(combo)
            return nil
        }
        let known = Set([worked.windowID, await desktop.focusedWindow(of: worked.pid)].compactMap { $0 })
        var opening = OpenedField(combo, in: worked.app)
        // Beside the user, a return given in a turn never reaches an address bar: the typing after ⌘T needs a loan too.
        if case .besideHim = aim, worked.app.isBrowser, combo.opensAddressBar { opening = .addressBar }
        // A browser's ⌘T opens a tab in the same window: nothing to wait for.
        let changesWindow = combo.changesWindow && !(worked.app.isBrowser && combo.opensAddressBar)
        let wait: Duration = opening == .goToFolder ? timing.sheetWait : changesWindow ? timing.windowWait : .zero
        let follow: @Sendable () async -> Void = { await self.follow(desktop, from: worked, known: known, within: wait) }
        let route = try await press(desktop, combo, aim: aim, foreground: foreground, follow: follow)
        // After a turn the focused window is the user's.
        if route != .restore, route != .turn { await follow() }
        lock.withLock {
            if let opening {
                opened = (opening, worked.pid)
            } else if opened?.field == .addressBar || combo.closesSheet {
                opened = nil
            }
        }
        return route
    }

    /// How long Finder keeps the focus it was lent while its Go to Folder sheet opens.
    static let sheetWait: Duration = .milliseconds(150)

    /// How long a window has to take focus after a shortcut that usually opens, closes or switches one.
    public static let windowWait: Duration = .milliseconds(400)

    /// Claude works in the window of `target`'s app that a key just gave focus to (⌘N's new document), so what it types
    /// next doesn't go into the old one. `known` are the windows focused before the key: the target, and the user's own
    /// when the user is in another window of the same app, which must never become Claude's.
    private func follow(_ desktop: any Desktop, from target: TargetWindow, known: Set<UInt32>, within wait: Duration) async {
        let deadline = ContinuousClock.now + wait
        while true {
            if let id = await desktop.focusedWindow(of: target.pid), !known.contains(id) {
                let focused = TargetApp(pid: target.pid, bundleID: target.bundleID, window: id, bounds: target.bounds)
                // `refresh` answers with another window of the app while this one isn't on screen yet.
                if let now = await desktop.refresh(focused), now.window == id { return await self.aim(at: now, desktop) }
            }
            guard ContinuousClock.now < deadline, !Task.isCancelled else { return }
            try? await Task.sleep(for: timing.followPoll)
        }
    }

    /// Sends `key`'s combo. `follow` runs inside a focus loan, before the user's window gets its focus back.
    private func press(_ desktop: any Desktop, _ combo: KeyCombo, aim: KeyAim, foreground: Bool,
                       follow: @escaping @Sendable () async -> Void) async throws -> InputRoute? {
        let target: TargetWindow
        switch aim {
        case .front:
            try await desktop.key(combo)
            return nil
        case .otherWindow(let other):
            target = other
        case .besideHim(let other):
            target = other
            // A new window would take the keyboard after the turn, from the user's; an address bar drops the return that ends a turn.
            let opensSomething = combo.changesWindow || target.app.isBrowser && combo.opensAddressBar || OpenedField(combo, in: target.app) != nil
            if !foreground, !opensSomething, openedField(in: target.pid) == nil, !dropsPostedKeys(target),
               try await takeTurn(desktop, in: target, [.key(combo)]).given == 1 { return .turn }
        case .awake(let other):
            target = other
            if foreground { break }
            // A browser's address bar takes its window's focus from a key, not from its menu item. A key that opens a window
            // waits for a gap in the user's typing, which a menu press can't.
            if combo.flags.contains(.maskCommand), !combo.changesWindow, OpenedField(combo, in: target.app) == nil,
               !(target.app.isBrowser && combo.opensAddressBar),
               await desktop.pressMenuShortcut(combo, in: target.pid) { return .axMenu }
            if !dropsPostedKeys(target), try await desktop.backgroundKey(combo, to: target.pid) { return .background }
        case .background(let other):
            target = other
            if foreground { break }
            if target.app.isBrowser && combo.opensAddressBar || OpenedField(combo, in: target.app) != nil {
                try await lend(desktop, to: target) {
                    try await Self.pressMenuOrKey(desktop, combo, in: target)
                    await follow()
                }
                return .restore
            }
            if openedField(in: target.pid) == .goToFolder { break }
            if combo.flags.contains(.maskCommand) {
                if await desktop.pressMenuShortcut(combo, in: target.pid) { return .axMenu }
            } else if !dropsPostedKeys(target), try await desktop.backgroundKey(combo, to: target.pid) {
                return .background
            }
        }
        try await lend(desktop, to: target) {
            try await desktop.key(combo)
            await follow()
        }
        return .restore
    }
}

private extension KeyCombo {
    /// Return or esc, with no modifiers: confirms or cancels a sheet.
    var closesSheet: Bool { flags.isEmpty && (isReturn || keyCode == Self.keyCodes["esc"]) }
}

/// Which Accessibility element a click may press instead of clicking: a bounded control or link containing the point,
/// never a container or a text field.
public enum AXPress {
    public static let roles: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXMenuItem", "AXMenuBarItem", "AXPopUpButton",
        "AXDisclosureTriangle", "AXTab", "AXIncrementor", "AXLink",
    ]
    /// Pressing one of these opens a list or menu, which takes the keyboard.
    public static let listOpeners: Set<String> = ["AXPopUpButton", "AXMenuBarItem"]
    /// A label or image inside a control or link: its parent is what gets pressed.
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

/// Claude's pointer gliding between two points: ease-out over `length`. Times are seconds on one clock.
public struct CursorGlide: Sendable, Equatable {
    public static let duration: TimeInterval = 0.14
    /// The pointer stays for the whole task; this long with no new move means the task forgot it.
    public static let idleFade: TimeInterval = 60
    /// After a finished task it stays this long, so its last action is seen.
    public static let farewell: TimeInterval = 2

    public let from: CGPoint
    public let to: CGPoint
    public let start: TimeInterval
    public let length: TimeInterval

    public init(from: CGPoint, to: CGPoint, start: TimeInterval, length: TimeInterval = Self.duration) {
        (self.from, self.to, self.start, self.length) = (from, to, start, length)
    }

    public var end: TimeInterval { start + length }

    public func isDone(at t: TimeInterval) -> Bool { t >= end }

    public func position(at t: TimeInterval) -> CGPoint {
        let progress = min(max((t - start) / length, 0), 1)
        let eased = 1 - pow(1 - progress, 3)
        return CGPoint(x: from.x + (to.x - from.x) * eased, y: from.y + (to.y - from.y) * eased)
    }
}
