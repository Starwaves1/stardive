import CoreGraphics
import Foundation
import Testing
@testable import StardiveCore

extension QuietInput.Timing {
    /// Every wait runs out soon. What the test's desktop does at once is seen by the first look, before any wait can.
    static var brief: Self {
        var timing = Self()
        (timing.typeProbe, timing.fieldSettle) = (.milliseconds(1), .milliseconds(1))
        (timing.sheetWait, timing.windowWait, timing.followPoll) = (.milliseconds(5), .milliseconds(5), .milliseconds(1))
        return timing
    }
}

/// Clicks and scrolls take the quietest route that works and borrow the user's pointer only when an app ignores the rest.
@Suite(.deadlockLimit)
struct QuietInputTests {
    let desktop = RecordingDesktop()
    let overlay = RecordingOverlay()
    let sink = LogSink()
    let quiet = QuietInput(timing: .brief)
    let safari = TargetApp(pid: 41, bundleID: "com.apple.Safari", window: 7, bounds: CGRect(x: 0, y: 0, width: 1440, height: 900))
    let notes = TargetApp(pid: 42, bundleID: "com.apple.Notes", window: 8, bounds: CGRect(x: 0, y: 0, width: 1440, height: 900))

    var tools: StardiveTools {
        StardiveTools(desktop: desktop, overlay: overlay, settle: .zero, seen: .testing, quiet: quiet, log: sink.write)
    }

    func text(_ out: ToolOutput) -> String { out.content.first?["text"]?.string ?? "" }

    func clickedPoint() async -> CGPoint? {
        for action in await desktop.actions {
            switch action {
            case .press(let p), .backgroundClick(let p, _, _, _), .click(let p, _, _): return p
            default: continue
            }
        }
        return nil
    }

    @Test func anAccessibilityPressNeedsNoOtherRoute() async {
        await desktop.quiet(press: true, app: safari, background: .unchanged)
        let out = await tools.call("click", ["x": 100, "y": 100])
        #expect(!out.isError)
        #expect(text(out).contains("(ax)"))
        let p = await clickedPoint()!
        #expect(await desktop.actions == [.press(p)])
    }

    @Test func aBackgroundClickThatChangesTheScreenIsDone() async {
        await desktop.quiet(app: safari, background: .changed)
        let out = await tools.call("click", ["x": 100, "y": 100])
        #expect(text(out).contains("(bg)"))
        let p = await clickedPoint()!
        #expect(await desktop.actions == [.backgroundClick(p, "com.apple.Safari")])
    }

    /// No visible change may still be a click that landed (a slow action, a copy, a toggle): it is never sent twice.
    /// Claude is told to check, and only its own `foreground` retry borrows the user's pointer: one click that showed nothing
    /// (2026-12-23, in Chrome) used to make the next 97 take the user's focus.
    @Test func anUnansweredBackgroundClickIsNeverRepeatedAndTheAppStaysQuiet() async {
        await desktop.quiet(app: safari, background: .unchanged)
        let first = await tools.call("click", ["x": 100, "y": 100])
        #expect(!first.isError)
        #expect(text(first).contains("(bg, unverified — no visible change; check the screenshot and click again with foreground: true if nothing happened)"))
        let p = await clickedPoint()!
        #expect(await desktop.actions == [.backgroundClick(p, "com.apple.Safari")])
        #expect(sink.lines.contains { $0.hasPrefix("com.apple.Safari showed no change after a background click") })

        await desktop.quiet(app: safari, background: .changed)
        #expect(text(await tools.call("click", ["x": 100, "y": 100])).contains("(bg)"))
        #expect(text(await tools.call("click", ["x": 100, "y": 100, "foreground": .bool(true)])).contains("(restore)"))
        #expect(text(await tools.call("click", ["x": 100, "y": 100])).contains("(bg)"))
        let quietClick = RecordingDesktop.Action.backgroundClick(p, "com.apple.Safari")
        #expect(await desktop.actions == [quietClick, quietClick, .click(p, .left, 1), quietClick])
    }

    @Test func anotherAppStillGetsTheQuietRoute() async {
        await desktop.quiet(app: safari, background: .unchanged)
        _ = await tools.call("click", ["x": 100, "y": 100])
        await desktop.quiet(app: notes, background: .changed)
        let out = await tools.call("click", ["x": 100, "y": 100])
        #expect(text(out).contains("(bg)"))
    }

    let zen = TargetApp(pid: 60, bundleID: "app.zen-browser.zen", window: 31, bounds: CGRect(x: 0, y: 0, width: 1440, height: 900))

    /// A posted click never reaches an inactive Gecko window, so none is wasted on it, the first time or later.
    @Test func aGeckoClickAccessibilityCantPressBorrowsThePointerAtOnce() async {
        await desktop.quiet(app: zen, background: .changed)
        for _ in 1...2 { #expect(text(await tools.call("click", ["x": 100, "y": 100])).contains("(restore)")) }
        let p = await clickedPoint()!
        #expect(await desktop.actions == [.click(p, .left, 1), .click(p, .left, 1)])
    }

    /// Everything Claude does in a window that wakes, the user never notices: no pointer, no focus.
    @Test(arguments: ["app.zen-browser.zen", "com.google.Chrome", "com.apple.Safari", "com.apple.TextEdit"])
    func anAwakeWindowNeverTakesOver(_ id: String) async throws {
        let app = TargetApp(pid: 60, bundleID: id, window: 31, bounds: CGRect(x: 0, y: 0, width: 1440, height: 900))
        await desktop.quiet(app: app, background: .changed)
        await desktop.set(wakes: 60)
        await desktop.set(keyWindow: 99, of: 60)
        for button in ["left", "right", "middle"] {
            #expect(text(await tools.call("click", ["x": 100, "y": 100, "button": .string(button)])).contains("(bg)"))
        }
        for combo in ["cmd+l", "cmd+t", "cmd+a", "return"] {
            #expect(text(await tools.call("key", ["combo": .string(combo)])).contains("(bg)"))
            #expect(text(await tools.call("type", ["text": "example.com\n"])).contains("(bg)"))
        }
        #expect(text(await tools.call("scroll", ["x": 100, "y": 100, "direction": "down"])).contains("(bg)"))
        #expect(await desktop.loans.isEmpty)
        let tookOver = await desktop.actions.contains { if case .click = $0 { true } else if case .scroll = $0 { true } else { false } }
        #expect(!tookOver)
        #expect(await desktop.front == 99)
    }

    /// A new window can bring its app forward for a moment; only the key route waits for a gap in the user's typing.
    @Test func anAwakeAppsNewWindowComesFromAKeyNotItsMenu() async throws {
        await desktop.quiet(app: notes, background: .changed)
        await desktop.set(wakes: 42)
        await desktop.set(menu: [try KeyCombo.parse("cmd+n"), try KeyCombo.parse("cmd+a")])
        _ = await tools.call("click", ["x": 100, "y": 100])
        #expect(text(await tools.call("key", ["combo": "cmd+n"])).contains("(bg)"))
        #expect(text(await tools.call("key", ["combo": "cmd+a"])).contains("(ax-menu)"))
    }

    @Test func foregroundStillLendsFocusToAnAwakeWindow() async {
        await desktop.quiet(app: zen, background: .changed)
        await desktop.set(wakes: 60)
        _ = await tools.call("click", ["x": 100, "y": 100])
        #expect(text(await tools.call("type", ["text": "hi", "foreground": .bool(true)])).contains("(restore)"))
        #expect(text(await tools.call("key", ["combo": "return", "foreground": .bool(true)])).contains("(restore)"))
    }

    @Test func aGeckoControlOrLinkIsStillPressed() async {
        await desktop.quiet(press: true, app: zen)
        #expect(text(await tools.call("click", ["x": 100, "y": 100])).contains("(ax)"))
    }

    @Test func aForegroundClickSkipsEveryQuietRoute() async {
        await desktop.quiet(press: true, app: safari, background: .changed)
        let out = await tools.call("click", ["x": 100, "y": 100, "foreground": .bool(true)])
        #expect(text(out).contains("(restore)"))
        let p = await clickedPoint()!
        #expect(await desktop.actions == [.click(p, .left, 1)])
        #expect(quiet.target?.pid == safari.pid)

        #expect(text(await tools.call("click", ["x": 100, "y": 100, "foreground": .bool(false)])).contains("(ax)"))
    }

    @Test(arguments: [("app.zen-browser.zen", true, true), ("org.mozilla.firefox", true, true), ("com.apple.Safari", false, true),
                      ("com.google.Chrome.canary", false, true), ("com.ardia.browser", false, true), ("com.apple.TextEdit", false, false), ("app.zen", false, false)])
    func browsersAreKnownByBundleID(_ id: String, _ gecko: Bool, _ browser: Bool) {
        let app = TargetApp(pid: 1, bundleID: id, window: 1, bounds: .zero)
        #expect(app.isGecko == gecko)
        #expect(app.isBrowser == browser)
    }

    @Test func aProcessWithoutABundleIDIsNoBrowser() {
        let app = TargetApp(pid: 1, bundleID: nil, window: 1, bounds: .zero)
        #expect(!app.isGecko && !app.isBrowser)
    }

    /// A background click not posted (no change signal, or a background app): the pointer is borrowed, the app isn't blamed.
    @Test func aSkippedBackgroundClickBorrowsThePointerWithoutRemembering() async {
        await desktop.quiet(app: safari, background: .skipped)
        _ = await tools.call("click", ["x": 100, "y": 100])
        _ = await tools.call("click", ["x": 100, "y": 100])
        let backgrounds = await desktop.actions.filter { if case .backgroundClick = $0 { true } else { false } }
        #expect(backgrounds.count == 2)
        #expect(!sink.lines.contains { $0.contains("after a background click") })
    }

    @Test(arguments: [("right", 1), ("middle", 2)]) func otherButtonsAlwaysBorrowThePointer(_ button: String, _ count: Int) async {
        await desktop.quiet(press: true, app: safari, background: .changed)
        let out = await tools.call("click", ["x": 100, "y": 100, "button": .string(button), "count": .number(Double(count))])
        #expect(text(out).contains("(restore)"))
        let p = await clickedPoint()!
        #expect(await desktop.actions == [.click(p, MouseButton(rawValue: button)!, count)])
    }

    /// A double-click is never an Accessibility press, but it is posted to the window like a single one.
    @Test func aDoubleClickIsPostedToTheWindow() async {
        await desktop.quiet(press: true, app: safari, background: .changed)
        let out = await tools.call("click", ["x": 100, "y": 100, "count": 2])
        #expect(text(out).contains("x2"))
        #expect(text(out).contains("(bg)"))
        let p = await clickedPoint()!
        #expect(await desktop.actions == [.backgroundClick(p, "com.apple.Safari", count: 2)])
    }

    @Test func noAppUnderThePointBorrowsThePointer() async {
        let out = await tools.call("click", ["x": 100, "y": 100])
        #expect(text(out).contains("(restore)"))
        #expect(await desktop.actions.count == 1)
    }

    @Test func aScrollTakesTheBackgroundRouteWhenItWorks() async {
        await desktop.quiet(app: safari, background: .changed)
        let out = await tools.call("scroll", ["x": 100, "y": 100, "direction": "down", "pixels": 320])
        #expect(text(out).contains("(bg)"))
        guard case .backgroundScroll(_, 0, -360, "com.apple.Safari")? = await desktop.actions.first else {
            Issue.record("expected a background scroll")
            return
        }
        #expect(await desktop.actions.count == 1)
    }

    /// Nothing moving is most often the end of the page, so it takes nothing from the user, then or later.
    @Test func aScrollThatMovesNothingIsReportedAndBorrowsNothing() async {
        await desktop.quiet(app: safari, background: .unchanged)
        for _ in 1...2 {
            let out = await tools.call("scroll", ["x": 100, "y": 100, "direction": "up"])
            #expect(text(out).contains("(bg, nothing moved — it may already be at the end; if not, retry with foreground: true)"))
        }
        let quietOnly = await desktop.actions.allSatisfy { if case .backgroundScroll(_, 0, 450, _) = $0 { true } else { false } }
        #expect(quietOnly)
        #expect(text(await tools.call("scroll", ["x": 100, "y": 100, "direction": "up", "foreground": .bool(true)])).contains("(restore)"))
    }

    @Test func aScrollInIPhoneMirroringUsesTheRealPointer() async {
        await desktop.quiet(app: TargetApp(pid: 43, bundleID: "com.apple.ScreenContinuity", window: 9, bounds: safari.bounds), background: .changed)
        #expect(text(await tools.call("scroll", ["x": 100, "y": 100, "direction": "down"])).contains("(restore)"))
    }

    @Test func clicksAndScrollsMoveClaudesPointerFirst() async {
        _ = await tools.call("click", ["x": 100, "y": 100])
        let p = await clickedPoint()!
        _ = await tools.call("scroll", ["x": 100, "y": 100, "direction": "down"])
        #expect(await overlay.cursor == [
            .cursorMove(x: p.x, y: p.y, action: .click),
            .cursorMove(x: p.x, y: p.y, action: .scrollDown),
        ])
    }

    @Test func aDragGrabsAtTheStartAndLetsGoAtTheEnd() async {
        let out = await tools.call("drag", ["from_x": 10, "from_y": 10, "to_x": 200, "to_y": 100])
        #expect(text(out).contains("(restore)"))
        guard case .drag(let from, let to)? = await desktop.actions.first else {
            Issue.record("expected a drag")
            return
        }
        #expect(await overlay.cursor == [
            .cursorMove(x: from.x, y: from.y, action: .dragStart),
            .cursorMove(x: to.x, y: to.y, action: .dragEnd),
        ])
    }

    @Test func typingAndKeysLeaveClaudesPointerAlone() async {
        _ = await tools.call("type", ["text": "hi"])
        _ = await tools.call("key", ["combo": "return"])
        #expect(await overlay.cursor.isEmpty)
    }

    @Test func noAppToShowThePointerNeverStopsTheClick() async {
        await overlay.failing("The Stardive app isn't running")
        let out = await tools.call("click", ["x": 100, "y": 100])
        #expect(!out.isError)
        #expect(await desktop.actions.count == 1)
    }
}

struct AXPressTests {
    let point = CGPoint(x: 50, y: 20)
    let button = CGRect(x: 40, y: 10, width: 80, height: 24)

    @Test(arguments: ["AXButton", "AXCheckBox", "AXRadioButton", "AXMenuItem", "AXMenuBarItem", "AXPopUpButton",
                      "AXDisclosureTriangle", "AXTab", "AXIncrementor", "AXLink"])
    func controlsAndLinksArePressed(_ role: String) {
        #expect(AXPress.eligible(role: role, actions: ["AXPress"], frame: button, at: point))
    }

    @Test(arguments: ["AXWindow", "AXGroup", "AXScrollArea", "AXWebArea", "AXTextField", "AXTextArea", "AXStaticText", "AXImage"])
    func containersFieldsAndTextAreClicked(_ role: String) {
        #expect(!AXPress.eligible(role: role, actions: ["AXPress"], frame: button, at: point))
    }

    @Test func aControlMustOfferPressAndHoldThePoint() {
        #expect(!AXPress.eligible(role: "AXButton", actions: ["AXShowMenu"], frame: button, at: point))
        #expect(!AXPress.eligible(role: "AXButton", actions: ["AXPress"], frame: button, at: CGPoint(x: 300, y: 300)))
        #expect(!AXPress.eligible(role: "AXButton", actions: ["AXPress"], frame: nil, at: point))
        #expect(!AXPress.eligible(role: nil, actions: ["AXPress"], frame: button, at: point))
    }

    /// A link wrapped around a whole card or page section is a container: the click may be meant for something inside it.
    @Test func aGiantLinkIsClickedInsteadOfPressed() {
        #expect(!AXPress.eligible(role: "AXLink", actions: ["AXPress"], frame: CGRect(x: 0, y: 0, width: 600, height: 100), at: point))
        #expect(!AXPress.eligible(role: "AXLink", actions: ["AXPress"], frame: CGRect(x: 0, y: 0, width: 300, height: 200), at: point))
        #expect(!AXPress.eligible(role: "AXLink", actions: [], frame: button, at: point))
    }

    @Test func hugeOrEmptyControlsAreClicked() {
        #expect(!AXPress.eligible(role: "AXButton", actions: ["AXPress"], frame: CGRect(x: 0, y: 0, width: 800, height: 40), at: point))
        #expect(!AXPress.eligible(role: "AXButton", actions: ["AXPress"], frame: CGRect(x: 0, y: 0, width: 100, height: 300), at: point))
        #expect(!AXPress.eligible(role: "AXButton", actions: ["AXPress"], frame: CGRect(x: 50, y: 20, width: 0, height: 0), at: point))
    }
}

struct AgentCursorTests {
    @Test(arguments: [
        OverlayRequest.cursorMove(x: 12.5, y: -40, action: .click),
        .cursorMove(x: 0, y: 0, action: nil),
        .cursorMove(x: 3, y: 4, action: .dragEnd),
        .cursorHide,
    ])
    func cursorRequestsCrossTheSocket(_ request: OverlayRequest) throws {
        let decoded = try JSONDecoder().decode(OverlayRequest.self, from: JSONEncoder().encode(request))
        #expect(decoded == request)
        #expect(!request.isPrivileged)
    }

    final class Seen: @unchecked Sendable {
        var moves: [(CGPoint, CursorAction?)] = []
        var hides = 0
    }

    func hooks(live: Bool, _ seen: Seen) -> OverlayHooks {
        var hooks = OverlayHooks(say: { _ in }, inputPaused: { false }, saidHost: { _ in false }, isLive: { live })
        hooks.cursorMove = { seen.moves.append(($0, $1)) }
        hooks.cursorHide = { seen.hides += 1 }
        return hooks
    }

    @Test func aMoveReachesThePointerOnlyDuringATask() {
        var board = DrawingBoard()
        let seen = Seen()
        #expect(board.apply(.cursorMove(x: 5, y: 6, action: .scrollDown), hooks(live: true, seen)).error == nil)
        #expect(seen.moves.count == 1)
        #expect(seen.moves.first?.0 == CGPoint(x: 5, y: 6))
        #expect(seen.moves.first?.1 == .scrollDown)

        #expect(board.apply(.cursorMove(x: 1, y: 1, action: .click), hooks(live: false, seen)).error != nil)
        #expect(seen.moves.count == 1)
        #expect(board.drawings.isEmpty)
    }

    @Test func hidingWorksWithOrWithoutATask() {
        var board = DrawingBoard()
        let seen = Seen()
        _ = board.apply(.cursorHide, hooks(live: false, seen))
        _ = board.apply(.cursorHide, hooks(live: true, seen))
        #expect(seen.hides == 2)
    }

    @Test func eachMouseActionHasItsOwnPicture() {
        #expect(CursorAction.click(.left, count: 1) == .click)
        #expect(CursorAction.click(.left, count: 2) == .doubleClick)
        #expect(CursorAction.click(.right, count: 1) == .rightClick)
        #expect(CursorAction.scroll(dx: 0, dy: -5) == .scrollDown)
        #expect(CursorAction.scroll(dx: 0, dy: 5) == .scrollUp)
        #expect(CursorAction.scroll(dx: -5, dy: 0) == .scrollRight)
        #expect(CursorAction.scroll(dx: 5, dy: 0) == .scrollLeft)
    }

    @Test func theGlideEasesOutAndLands() {
        let glide = CursorGlide(from: CGPoint(x: 0, y: 0), to: CGPoint(x: 100, y: -50), start: 10)
        #expect(glide.position(at: 9) == CGPoint(x: 0, y: 0))
        #expect(glide.position(at: 10) == CGPoint(x: 0, y: 0))
        let half = glide.position(at: 10 + CursorGlide.duration / 2)
        #expect(half.x > 50 && half.x < 100)
        #expect(half.y < -25 && half.y > -50)
        #expect(!glide.isDone(at: 10 + CursorGlide.duration / 2))
        #expect(glide.isDone(at: 10 + CursorGlide.duration))
        #expect(glide.position(at: 11) == CGPoint(x: 100, y: -50))
    }
}

/// The background-input probe: a fresh change in the target window, near the click for a click, counts as it landing.
struct ProbeTests {
    /// Cell (col, row) on the 64×40 grid.
    func cell(_ x: Int, _ y: Int) -> Int { y * DirtyCells.columns + x }

    @Test func freshCellsCountAndAnimationDoesnt() {
        let caret: Set<Int> = [5]
        var probe = BackgroundProbe(before: [caret, caret, caret])
        probe.frame(caret)
        #expect(!probe.landed)
        probe.frame([6])
        #expect(probe.landed)
    }

    @Test func changesOutsideTheTargetWindowDontCount() {
        var probe = BackgroundProbe(focus: [1, 2, 3])
        probe.frame([40, 41])
        #expect(!probe.landed)
        probe.frame([2])
        #expect(probe.landed)
    }

    /// A caret blinking far from the click, with no history to know it by, is not the click landing.
    @Test func oneDistantBlinkIsNotAClickLanding() {
        var probe = BackgroundProbe(target: cell(10, 10))
        probe.frame([cell(40, 30)])
        probe.frame([cell(40, 30)])
        probe.frame([cell(13, 10)])
        #expect(!probe.landed)
    }

    @Test(arguments: [(10, 10), (12, 12), (8, 9), (12, 8)])
    func aChangeAtTheClickCounts(_ x: Int, _ y: Int) {
        var probe = BackgroundProbe(target: cell(10, 10))
        probe.frame([cell(x, y)])
        #expect(probe.landed)
    }

    @Test func threeChangedCellsAnywhereInTheWindowCount() {
        var probe = BackgroundProbe(focus: [cell(40, 30), cell(41, 30), cell(50, 5), cell(10, 10)], target: cell(10, 10))
        probe.frame([cell(40, 30), cell(41, 30)])
        #expect(!probe.landed)
        probe.frame([cell(50, 5), cell(60, 39)])
        #expect(probe.landed)
    }

    @Test func aScrollCountsAnyFreshCell() {
        var probe = BackgroundProbe(target: nil)
        probe.frame([cell(63, 39)])
        #expect(probe.landed)
    }

    @Test func theClickedCellComesFromItsPointOnTheDisplay() {
        let display = CGSize(width: 1280, height: 800)
        #expect(DirtyCells.cell(at: .zero, source: display) == 0)
        #expect(DirtyCells.cell(at: CGPoint(x: 1279, y: 799), source: display) == cell(63, 39))
        #expect(DirtyCells.cell(at: CGPoint(x: 205, y: 105), source: display) == cell(10, 5))
        #expect(DirtyCells.cell(at: CGPoint(x: 1280, y: 10), source: display) == nil)
        #expect(DirtyCells.cell(at: CGPoint(x: -1, y: 10), source: display) == nil)
    }

    @Test func nearnessDoesntWrapAcrossRows() {
        #expect(DirtyCells.near(cell(63, 5), cell(62, 6), radius: 2))
        #expect(!DirtyCells.near(cell(63, 5), cell(0, 6), radius: 2))
    }

    @Test func peekingAtTheHistoryLeavesItForTheSettleThatFollows() {
        var history = AnimationHistory()
        let t = Date(timeIntervalSince1970: 1000)
        history.record([1], at: t)
        history.record([1], at: t + 0.1)
        #expect(history.recent(at: t + 0.2) == [[1], [1]])
        #expect(history.actionStarted(at: t + 0.3) == [[1], [1]])
        #expect(history.recent(at: t + 0.4).isEmpty)
    }
}

/// Borrowing the pointer never cuts the user's own drag: it waits for the user to let go, and gives up if the user doesn't.
struct PointerLoanTests {
    @Test func noButtonHeldGoesAtOnce() async throws {
        try await PointerLoan.awaitRelease(within: .milliseconds(50), poll: .milliseconds(1)) { false }
    }

    @Test func aButtonLetGoInTimeGoesAhead() async throws {
        var polls = 0
        try await PointerLoan.awaitRelease(within: .seconds(5), poll: .milliseconds(1)) {
            polls += 1
            return polls < 4
        }
        #expect(polls == 4)
    }

    @Test func aButtonStillHeldAtTheDeadlineThrows() async {
        do {
            try await PointerLoan.awaitRelease(within: .milliseconds(30), poll: .milliseconds(5)) { true }
            Issue.record("expected the loan to be refused")
        } catch {
            #expect("\(error)" == "the user is holding a mouse button; try again in a moment.")
        }
    }
}

/// Claude works in its own window on one display while the user keeps the user's on another: input follows Claude's window,
/// keys reach it without taking the user's focus, and Claude looks at (and settles on) its own display.
struct TargetWindowTests {
    let desktop = RecordingDesktop()
    let overlay = RecordingOverlay()
    let sink = LogSink()
    var quiet = QuietInput(timing: .brief)
    /// Claude's Safari on the DELL (display 2); the user's own app (pid 99) is frontmost on the built-in display.
    let safari = TargetApp(pid: 41, bundleID: "com.apple.Safari", window: 7, bounds: CGRect(x: -1900, y: -100, width: 1200, height: 800))

    var tools: StardiveTools {
        StardiveTools(desktop: desktop, overlay: overlay, settle: .zero, gatePoll: .milliseconds(5), seen: .testing, quiet: quiet, log: sink.write)
    }

    func text(_ out: ToolOutput) -> String { out.content.first?["text"]?.string ?? "" }

    @Test func outsideTestsItWaitsThisLong() {
        let timing = QuietInput.Timing()
        #expect((timing.probe, timing.typeProbe, timing.fieldSettle) == (.milliseconds(250), .milliseconds(200), .milliseconds(50)))
        #expect((timing.sheetWait, timing.windowWait, timing.followPoll) == (.milliseconds(150), .milliseconds(400), .milliseconds(20)))
    }

    func twoDisplays() async {
        await desktop.set(displays: [DisplayToolTests.main, DisplayToolTests.left], front: 1)
    }

    /// A background click into Claude's window; the actions recorded after it.
    func clickIntoSafari() async -> Int {
        await twoDisplays()
        await desktop.quiet(app: safari, background: .changed)
        _ = await tools.call("click", ["x": 100, "y": 100, "display": 2])
        return await desktop.actions.count
    }

    func actions(after n: Int) async -> [RecordingDesktop.Action] { Array(await desktop.actions.dropFirst(n)) }

    var safariTarget: TargetWindow {
        TargetWindow(pid: 41, windowID: 7, bundleID: "com.apple.Safari", displayID: 2, bounds: safari.bounds)
    }

    @Test(arguments: ["click", "scroll", "drag"])
    func pointerInputAimsAtTheWindowUnderIt(_ tool: String) async {
        await twoDisplays()
        await desktop.quiet(app: safari)
        let args: [String: JSONValue] = switch tool {
        case "drag": ["from_x": 100, "from_y": 100, "to_x": 200, "to_y": 200, "display": 2]
        case "scroll": ["x": 100, "y": 100, "direction": "down", "display": 2]
        default: ["x": 100, "y": 100, "display": 2]
        }
        #expect(!(await tools.call(tool, args)).isError)
        #expect(quiet.target == safariTarget)
    }

    /// An unchanged probe still means Claude is working in that window.
    @Test func aClickAimsEvenWhenItBorrowsThePointer() async {
        await twoDisplays()
        await desktop.quiet(app: safari, background: .skipped)
        _ = await tools.call("click", ["x": 100, "y": 100, "display": 2, "button": "right"])
        #expect(quiet.target == safariTarget)
    }

    @Test func clickingWhereNoAppIsKeepsTheTarget() async {
        _ = await clickIntoSafari()
        await desktop.quiet(app: nil)
        _ = await tools.call("click", ["x": 5, "y": 5, "display": 2])
        #expect(quiet.target == safariTarget)
    }

    @Test func openAppAimsAtItsWindowWithoutTakingFocusAndLooksAtItsDisplay() async {
        await twoDisplays()
        await desktop.set(appWindow: TargetApp(pid: 50, bundleID: "com.apple.TextEdit", window: 30,
                                               bounds: CGRect(x: -1500, y: 0, width: 600, height: 400)), named: "TextEdit")
        let out = await tools.call("open_app", ["name": "TextEdit"])
        #expect(text(out).hasPrefix("open app TextEdit, working in its window on DELL U2720Q (display 2)"))
        #expect(quiet.target?.pid == 50)
        #expect(quiet.target?.displayID == 2)
        #expect(await desktop.shots == [2])
        _ = await tools.call("type", ["text": "hi"])
        #expect(await desktop.actions == [.openApp("TextEdit"), .backgroundType("hi", pid: 50)])
    }

    /// Typing meant for the app just opened must never land in the window Claude worked in before it.
    @Test func openAppWithNoWindowYetForgetsTheOldTargetAndSaysToClick() async {
        let n = await clickIntoSafari()
        let out = await tools.call("open_app", ["name": "Calculator"])
        #expect(text(out).hasPrefix("Opened Calculator, but couldn't find its window yet — click into it before typing"))
        #expect(quiet.target == nil)
        _ = await tools.call("type", ["text": "hi"])
        #expect(await actions(after: n) == [.openApp("Calculator"), .type("hi")])
    }

    @Test func openURLAimsAtTheBrowserWindowItOpenedIn() async {
        _ = await clickIntoSafari()
        let zen = TargetApp(pid: 60, bundleID: "app.zen-browser.zen", window: 31, bounds: CGRect(x: 0, y: 0, width: 1440, height: 900))
        await desktop.set(browserWindow: zen)
        let out = await tools.call("open_url", ["url": "https://example.com"])
        #expect(text(out).hasPrefix("open url example.com, working in its browser window on Built-in Retina Display (display 1"))
        #expect(quiet.target == TargetWindow(zen, in: [DisplayToolTests.main, DisplayToolTests.left]))
        #expect(await desktop.shots.last == 1)
    }

    @Test func openURLWithNoBrowserWindowForgetsTheOldTargetAndSaysToClick() async {
        let n = await clickIntoSafari()
        let out = await tools.call("open_url", ["url": "https://example.com"])
        #expect(text(out).hasPrefix("Opened example.com, but couldn't find its browser window yet — click into it before typing"))
        #expect(quiet.target == nil)
        _ = await tools.call("key", ["combo": "return"])
        #expect(await actions(after: n) == [.openURL(URL(string: "https://example.com")!), .key(try! KeyCombo.parse("return"))])
    }

    @Test func moveWindowAimsAtTheMovedWindow() async {
        await twoDisplays()
        await desktop.set(windows: [WindowInfo(app: "Spotify", pid: 9, title: "Spotify", bounds: CGRect(x: 100, y: 100, width: 1000, height: 700), display: 1)])
        let moved = TargetApp(pid: 9, bundleID: "com.spotify.client", window: 12, bounds: CGRect(x: -1460, y: 23, width: 1000, height: 700))
        await desktop.set(appWindow: moved, named: "Spotify")
        _ = await tools.call("move_window", ["app": "Spotify", "display": "dell"])
        #expect(quiet.target == TargetWindow(pid: 9, windowID: 12, bundleID: "com.spotify.client", displayID: 2, bounds: moved.bounds))
    }

    /// the user's window is frontmost on display 1; Claude's screenshots stay on its own display 2.
    @Test func screenshotsFollowClaudesWindowNotTheFrontmostOne() async {
        _ = await clickIntoSafari()
        _ = await tools.call("screenshot", [:])
        _ = await tools.call("key", ["combo": "down"])
        #expect(await desktop.shots == [2, 2, 2])
        _ = await tools.call("screenshot", ["display": "main"])
        #expect(await desktop.shots.last == 1)
    }

    @Test func withNoTargetScreenshotsFollowTheFrontmostWindow() async {
        await twoDisplays()
        _ = await tools.call("screenshot", [:])
        #expect(await desktop.shots == [1])
    }

    /// A window manager retiles Claude's window onto the other display: the next screenshot follows it there.
    @Test func theTargetIsReadLiveSoRetilingNeverStalesIt() async {
        _ = await clickIntoSafari()
        let retiled = TargetApp(pid: 41, bundleID: "com.apple.Safari", window: 7, bounds: CGRect(x: 0, y: 0, width: 720, height: 900))
        await desktop.set(window: 7, now: retiled)
        _ = await tools.call("screenshot", [:])
        #expect(await desktop.shots.last == 1)
        #expect(quiet.target?.bounds == retiled.bounds)
        #expect(quiet.target?.displayID == 1)
    }

    @Test func aTargetWhoseAppQuitIsForgotten() async {
        let n = await clickIntoSafari()
        await desktop.set(window: 7, now: nil)
        _ = await tools.call("screenshot", [:])
        #expect(await desktop.shots.last == 1)
        #expect(quiet.target == nil)
        _ = await tools.call("type", ["text": "x"])
        #expect(await actions(after: n) == [.type("x")])
    }

    /// Only changes inside Claude's window count toward settling: the user typing beside it isn't the action still moving.
    @Test func settleWatchesClaudesWindowOnItsDisplay() async {
        _ = await clickIntoSafari()
        #expect(await desktop.settleFocus == [safari.bounds])
        _ = await tools.call("click", ["x": 10, "y": 10, "display": "main"])
        #expect(await desktop.settleFocus.last == .some(nil))
    }

    @Test func typingGoesToClaudesAppAloneInChunksAndNeverReachesTheLog() async {
        let n = await clickIntoSafari()
        let out = await tools.call("type", ["text": "hunter2 secret"])
        #expect(!out.isError)
        #expect(await actions(after: n) == [.backgroundType("hunter2 secr", pid: 41), .backgroundType("et", pid: 41)])
        #expect(sink.lines.contains("typed 14 characters (bg), settled in 120 ms"))
        #expect(!sink.lines.joined().contains("hunter2"))
        #expect(!sink.lines.joined().contains("secr"))
    }

    @Test func typingIntoTheFrontmostTargetPostsAsBefore() async {
        let n = await clickIntoSafari()
        await desktop.focus(41)
        _ = await tools.call("type", ["text": "hi"])
        #expect(await actions(after: n) == [.type("hi")])
        #expect(sink.lines.contains("typed 2 characters, settled in 120 ms"))
    }

    /// The user's voice hold still stops background typing between chunks.
    @Test func aHoldMidTypingStillStopsBackgroundTyping() async {
        let n = await clickIntoSafari()
        let overlay = overlay
        await desktop.onType { typed in if typed == 1 { await overlay.pause(looks: 2) } }
        let out = await tools.call("type", ["text": .string(String(repeating: "y", count: 30))])
        #expect(out.isError)
        #expect(text(out).contains("Typed up to 12 of 30 characters before the user started talking"))
        #expect(await actions(after: n) == [.backgroundType(String(repeating: "y", count: 12), pid: 41)])
    }

    @Test(arguments: ["return", "tab", "esc", "down", "ctrl+a", "shift+tab"])
    func plainKeysGoToClaudesAppAlone(_ combo: String) async throws {
        let n = await clickIntoSafari()
        let out = await tools.call("key", ["combo": .string(combo)])
        #expect(text(out).hasPrefix("key \(combo) (bg)"))
        #expect(await actions(after: n) == [.backgroundKey(try KeyCombo.parse(combo), pid: 41)])
    }

    @Test func aCommandShortcutPressesItsMenuItem() async throws {
        let n = await clickIntoSafari()
        let selectAll = try KeyCombo.parse("cmd+a")
        await desktop.set(menu: [selectAll])
        let out = await tools.call("key", ["combo": "cmd+a"])
        #expect(text(out).hasPrefix("key cmd+a (ax-menu)"))
        #expect(await actions(after: n) == [.menuShortcut(selectAll, pid: 41)])
    }

    @Test func aCommandShortcutNoMenuHasBorrowsFocusAndGivesItBack() async throws {
        let n = await clickIntoSafari()
        await desktop.set(menu: [try KeyCombo.parse("cmd+a")])
        let out = await tools.call("key", ["combo": "cmd+l"])
        #expect(text(out).hasPrefix("key cmd+l (restore)"))
        #expect(await actions(after: n) == [.lendFocus(try KeyCombo.parse("cmd+l"), pid: 41, window: 7)])
    }

    @Test func keysForTheFrontmostTargetOrNoTargetPostAsBefore() async throws {
        _ = await tools.call("key", ["combo": "cmd+s"])
        let n = await clickIntoSafari()
        await desktop.focus(41)
        let out = await tools.call("key", ["combo": "cmd+s"])
        #expect(text(out).hasPrefix("key cmd+s, "))
        #expect(await desktop.actions.first == .key(try KeyCombo.parse("cmd+s")))
        #expect(await actions(after: n) == [.key(try KeyCombo.parse("cmd+s"))])
    }

    /// A click that showed nothing says nothing about typing, which has its own check: neither takes the user's focus.
    @Test func anUnansweredBackgroundClickLeavesKeysAndTypingQuiet() async throws {
        await twoDisplays()
        await desktop.quiet(app: safari, background: .unchanged)
        _ = await tools.call("click", ["x": 100, "y": 100, "display": 2])
        let n = await desktop.actions.count
        let typed = await tools.call("type", ["text": "hi"])
        #expect(text(typed).hasPrefix("typed 2 characters (bg)"))
        _ = await tools.call("key", ["combo": "return"])
        #expect(await actions(after: n) == [
            .backgroundType("hi", pid: 41), .backgroundKey(try KeyCombo.parse("return"), pid: 41),
        ])
    }

    let url = "amazon.com/your-orders/search?search=microphone"
    var urlChunks: [String] { ["amazon.com/y", "our-orders/s", "earch?search", "=microphone"] }
    static let unverified = "(bg, unverified — no visible change; check the screenshot and retry with foreground: true if nothing appeared)"

    /// Typing neither its field nor its window showed is reported, never typed again: it may have landed all the same.
    /// That app borrows focus from then on.
    @Test(arguments: ["", nil] as [String?])
    func typingNothingShowedIsReportedUnverifiedAndNeverRetyped(_ field: String?) async throws {
        let n = await clickIntoSafari()
        await desktop.set(field: field, of: 41, dropsPostedTyping: true)
        let out = await tools.call("type", ["text": .string(url)])
        #expect(!out.isError)
        #expect(text(out).hasPrefix("typed up to 12 of 47 characters \(Self.unverified)"))
        #expect(await actions(after: n) == [.backgroundType(urlChunks[0], pid: 41)])
        #expect(await desktop.loans.isEmpty)
        #expect(sink.lines.contains("com.apple.Safari showed no change after background typing; lending it focus for keys this session"))

        let m = await desktop.actions.count
        #expect(text(await tools.call("type", ["text": "yo"])).hasPrefix("typed 2 characters (restore)"))
        _ = await tools.call("key", ["combo": "tab"])
        #expect(await actions(after: m) == [.lendType("yo", pid: 41, window: 7), .lendFocus(try KeyCombo.parse("tab"), pid: 41, window: 7)])
    }

    /// Once the first chunk shows no sign of landing, the other two aren't sent after it.
    @Test func anUnverifiedFirstChunkStopsTheRest() async {
        let n = await clickIntoSafari()
        await desktop.set(field: "", of: 41, dropsPostedTyping: true)
        let out = await tools.call("type", ["text": "aaaaaaaaaaaabbbbbbbbbbbbcccccc"])
        #expect(!out.isError)
        #expect(text(out).hasPrefix("typed up to 12 of 30 characters \(Self.unverified)"))
        #expect(await actions(after: n) == [.backgroundType("aaaaaaaaaaaa", pid: 41)])
        #expect(await desktop.loans.isEmpty)
    }

    /// With no change signal nothing says the app dropped the first chunk, so the rest follows it.
    @Test func typingNothingCouldCheckIsSentWhole() async {
        let n = await clickIntoSafari()
        await desktop.set(typingShows: .skipped)
        #expect(text(await tools.call("type", ["text": .string(url)])).hasPrefix("typed up to 47 of 47 characters \(Self.unverified)"))
        #expect(await actions(after: n) == urlChunks.map { .backgroundType($0, pid: 41) })
    }

    /// An inactive Zen takes the keys while Accessibility still shows the old text: the screen's change settles it.
    @Test func typingOnlyTheScreenShowedIsVerifiedAndNotProbedAgain() async {
        let n = await clickIntoSafari()
        await desktop.set(field: "", of: 41)
        await desktop.set(staleField: 41)
        #expect(text(await tools.call("type", ["text": .string(url)])).hasPrefix("typed 47 characters (bg),"))
        #expect(text(await tools.call("type", ["text": "hi"])).hasPrefix("typed 2 characters (bg),"))
        #expect(await actions(after: n) == (urlChunks + ["hi"]).map { .backgroundType($0, pid: 41) })
        #expect(await desktop.probes == 1)
    }

    @Test func typingOnlyItsFieldShowedIsVerified() async {
        let n = await clickIntoSafari()
        await desktop.set(field: "", of: 41)
        await desktop.set(typingShows: .unchanged)
        #expect(text(await tools.call("type", ["text": "hi"])).hasPrefix("typed 2 characters (bg),"))
        _ = await tools.call("type", ["text": "yo"])
        #expect(await actions(after: n) == [.backgroundType("hi", pid: 41), .backgroundType("yo", pid: 41)])
        #expect(await desktop.probes == 1)
    }

    /// No change signal: typed once all the same, judged by its field alone.
    @Test func withoutAScreenSignalItsFieldDecides() async {
        let n = await clickIntoSafari()
        await desktop.set(field: "", of: 41)
        await desktop.set(typingShows: .skipped)
        #expect(text(await tools.call("type", ["text": "hi"])).hasPrefix("typed 2 characters (bg),"))
        #expect(await actions(after: n) == [.backgroundType("hi", pid: 41)])
    }

    /// With no signal of any kind the app isn't blamed, but Claude is still told to look.
    @Test func typingNothingCouldCheckIsUnverifiedWithoutBlamingTheApp() async {
        let n = await clickIntoSafari()
        await desktop.set(typingShows: .skipped)
        for _ in 1...2 { #expect(text(await tools.call("type", ["text": "hi"])).contains(Self.unverified)) }
        #expect(await actions(after: n) == [.backgroundType("hi", pid: 41), .backgroundType("hi", pid: 41)])
        #expect(await desktop.loans.isEmpty)
    }

    /// The user's app, borrowed once for the whole text and handed back, however many chunks it takes.
    @Test func lentTypingTakesOneLoanForEveryChunk() async {
        let n = await clickIntoSafari()
        let out = await tools.call("type", ["text": .string(url), "foreground": .bool(true)])
        #expect(text(out).hasPrefix("typed 47 characters (restore)"))
        #expect(await actions(after: n) == urlChunks.map { .lendType($0, pid: 41, window: 7) })
        #expect(await desktop.loans == [.init(from: 99, to: 41, back: 99)])
        #expect(await desktop.probes == 0)
    }

    /// The user's voice ends the loan at once, before the wait for the user to finish, so the user's focus isn't held while the user talks.
    @Test func hisVoiceMidLoanHandsFocusBackBeforeHeIsDoneTalking() async {
        let n = await clickIntoSafari()
        let (overlay, desktop) = (overlay, desktop)
        await desktop.onType { typed in if typed == 2 { await overlay.pause(true) } }
        let tools = tools
        let call = Task { [url] in await tools.call("type", ["text": .string(url), "foreground": .bool(true)]) }
        while await desktop.loans.isEmpty { try? await Task.sleep(for: .milliseconds(2)) }
        #expect(await overlay.paused)
        #expect(await desktop.front == 99)
        await overlay.pause(false)
        let out = await call.value
        #expect(out.isError)
        #expect(text(out).contains("Typed up to 24 of 47 characters before the user started talking"))
        #expect(await actions(after: n) == urlChunks.prefix(2).map { .lendType($0, pid: 41, window: 7) })
        #expect(await desktop.loans == [.init(from: 99, to: 41, back: 99)])
    }

    /// The user switches to another app mid-loan: the rest isn't typed into it, and it isn't taken from the user for the app the user left.
    @Test func focusHeTakesBackMidLoanIsBorrowedAgainForTheRest() async {
        let n = await clickIntoSafari()
        let desktop = desktop
        await desktop.onType { typed in if typed == 2 { await desktop.focus(55) } }
        let out = await tools.call("type", ["text": .string(url), "foreground": .bool(true)])
        #expect(!out.isError)
        #expect(await actions(after: n) == urlChunks.map { .lendType($0, pid: 41, window: 7) })
        #expect(await desktop.loans == [.init(from: 99, to: 41, back: 55), .init(from: 55, to: 41, back: 55)])
    }

    @Test func aSecondLoanThatFailsSaysHowMuchIsAlreadyTyped() async {
        let n = await clickIntoSafari()
        let desktop = desktop
        await desktop.allow(loans: 1)
        await desktop.onType { typed in if typed == 2 { await desktop.focus(55) } }
        let out = await tools.call("type", ["text": .string(url), "foreground": .bool(true)])
        #expect(out.isError)
        #expect(text(out) == "Error: Typed 24 characters, then lost focus. couldn't give that app focus for the input")
        #expect(await actions(after: n).count == 2)
        #expect(await desktop.front == 55)
    }

    @Test func aForegroundKeyIsPressedOnALoanNotPostedOrPickedFromAMenu() async throws {
        let n = await clickIntoSafari()
        let (copy, down) = (try KeyCombo.parse("cmd+c"), try KeyCombo.parse("down"))
        await desktop.set(menu: [copy])
        for combo in ["cmd+c", "down"] {
            #expect(text(await tools.call("key", ["combo": .string(combo), "foreground": .bool(true)])).hasPrefix("key \(combo) (restore)"))
        }
        #expect(await actions(after: n) == [.lendFocus(copy, pid: 41, window: 7), .lendFocus(down, pid: 41, window: 7)])
    }

    /// A browser opens its address bar unfocused in an inactive window, so the menu item is pressed on a loan; the URL typed
    /// next still goes in the background.
    @Test(arguments: ["cmd+t", "cmd+l"]) func aBrowsersAddressBarOpensOnALoan(_ shortcut: String) async throws {
        let n = await clickIntoSafari()
        let combo = try KeyCombo.parse(shortcut)
        await desktop.set(menu: [combo])
        #expect(text(await tools.call("key", ["combo": .string(shortcut)])).hasPrefix("key \(shortcut) (restore)"))
        #expect(await desktop.loans == [.init(from: 99, to: 41, back: 99)])
        #expect(text(await tools.call("type", ["text": "example.com"])).hasPrefix("typed 11 characters (bg)"))
        #expect(await actions(after: n) == [.menuShortcut(combo, pid: 41), .backgroundType("example.com", pid: 41)])
    }

    /// A Gecko window's first activation gives the page focus whatever was opened, so it gets that over with first, once.
    @Test func aGeckoWindowThatNeverHeldFocusIsActivatedOnceBeforeItsAddressBarOpens() async throws {
        await twoDisplays()
        let zen = TargetApp(pid: 60, bundleID: "app.zen-browser.zen", window: 31, bounds: safari.bounds)
        await desktop.quiet(press: true, app: zen)
        _ = await tools.call("click", ["x": 100, "y": 100, "display": 2])
        let n = await desktop.actions.count
        let newTab = try KeyCombo.parse("cmd+t")
        await desktop.set(menu: [newTab])
        let loan = RecordingDesktop.Loan(from: 99, to: 60, back: 99)
        _ = await tools.call("key", ["combo": "cmd+t"])
        #expect(await desktop.loans == [loan, loan])
        _ = await tools.call("key", ["combo": "cmd+t"])
        #expect(await desktop.loans == [loan, loan, loan])
        #expect(await actions(after: n) == [.menuShortcut(newTab, pid: 60), .menuShortcut(newTab, pid: 60)])
    }

    @Test func aGeckoWindowAClickActivatedNeedsNoSecondActivation() async throws {
        await twoDisplays()
        await desktop.quiet(app: TargetApp(pid: 60, bundleID: "app.zen-browser.zen", window: 31, bounds: safari.bounds))
        _ = await tools.call("click", ["x": 100, "y": 100, "display": 2])
        await desktop.set(menu: [try KeyCombo.parse("cmd+t")])
        _ = await tools.call("key", ["combo": "cmd+t"])
        #expect(await desktop.loans.count == 1)
    }

    let zen = TargetApp(pid: 60, bundleID: "app.zen-browser.zen", window: 31, bounds: CGRect(x: 0, y: 0, width: 1440, height: 900))
    let finder = TargetApp(pid: 70, bundleID: "com.apple.finder", window: 51, bounds: CGRect(x: 0, y: 0, width: 900, height: 600))
    let openLocation = KeyCombo(keyCode: 37, flags: .maskCommand)
    let goTo = KeyCombo(keyCode: 5, flags: [.maskCommand, .maskShift])

    /// Claude's window is `app`'s, activated once already, with `shortcut` just pressed; the actions recorded after it.
    func press(_ shortcut: KeyCombo, _ name: String, in app: TargetApp) async -> Int {
        await twoDisplays()
        await desktop.quiet(app: app)
        _ = await tools.call("click", ["x": 100, "y": 100, "display": 2])
        await desktop.set(menu: [shortcut])
        #expect(text(await tools.call("key", ["combo": .string(name)])).hasPrefix("key \(name) (restore)"))
        return await desktop.actions.count
    }

    /// The bar's old text may have lost its selection since ⌘L, and the new URL went after it: it is selected again under the
    /// loan the URL is typed on. Only that typing: the next adds to it.
    @Test func typingAfterCommandLInZenReplacesTheAddress() async {
        let n = await press(openLocation, "cmd+l", in: zen)
        #expect(text(await tools.call("type", ["text": "example.com/ab"])).hasPrefix("typed 14 characters (restore)"))
        #expect(await desktop.loans.count == 2)
        #expect(text(await tools.call("type", ["text": "c"])).hasPrefix("typed 1 characters (bg)"))
        #expect(await actions(after: n) == [
            .menuShortcut(openLocation, pid: 60), .lendType("example.com/", pid: 60, window: 31), .lendType("ab", pid: 60, window: 31),
            .backgroundType("c", pid: 60),
        ])
        #expect(await desktop.loans.allSatisfy { $0 == .init(from: 99, to: 60, back: 99) })
    }

    /// Zen comes forward once it navigates, after a loan is over; only a return posted in the background is watched for that.
    @Test func aReturnTypedWithTheAddressIsPostedAfterTheLoan() async {
        let n = await press(openLocation, "cmd+l", in: zen)
        #expect(text(await tools.call("type", ["text": "a.com\n"])).hasPrefix("typed 6 characters (restore)"))
        #expect(await actions(after: n) == [
            .menuShortcut(openLocation, pid: 60), .lendType("a.com", pid: 60, window: 31), .backgroundType("\n", pid: 60),
        ])
    }

    /// Stopped partway, Claude types the rest: selecting the address again would erase the part already there.
    @Test func theRestOfAnInterruptedAddressIsAddedNotReplaced() async {
        let n = await press(openLocation, "cmd+l", in: zen)
        let overlay = overlay
        await desktop.onType { typed in if typed == 1 { await overlay.pause(looks: 2) } }
        #expect(await tools.call("type", ["text": "example.com/abc"]).isError)
        #expect(!(await tools.call("type", ["text": "abc"]).isError))
        #expect(await actions(after: n) == [
            .menuShortcut(openLocation, pid: 60), .lendType("example.com/", pid: 60, window: 31), .backgroundType("abc", pid: 60),
        ])
    }

    /// A loan refused before anything was typed leaves the address to replace on the next try.
    @Test func anAddressNotTypedYetIsStillReplacedOnTheNextTry() async {
        let n = await press(openLocation, "cmd+l", in: zen)
        await desktop.allow(loans: 1)
        #expect(await tools.call("type", ["text": "a.com"]).isError)
        await desktop.allow(loans: .max)
        _ = await tools.call("type", ["text": "a.com"])
        #expect(await actions(after: n) == [.menuShortcut(openLocation, pid: 60), .lendType("a.com", pid: 60, window: 31)])
    }

    /// Anything done in between may have moved on from the address bar, whose text must then be left alone.
    @Test(arguments: ["click", "key", "open_url"]) func anotherActionAfterCommandLLeavesTheAddressAlone(_ tool: String) async {
        _ = await press(openLocation, "cmd+l", in: zen)
        await desktop.set(browserWindow: zen)
        let args: [String: JSONValue] = ["click": ["x": 100, "y": 100, "display": 2], "key": ["combo": "tab"], "open_url": ["url": "https://a.com"]][tool]!
        #expect(!(await tools.call(tool, args).isError))
        let n = await desktop.actions.count
        _ = await tools.call("type", ["text": "hi"])
        #expect(await actions(after: n) == [.backgroundType("hi", pid: 60)])
    }

    /// Finder's sheet drops input while Finder is inactive: it opens, is typed in and confirmed on loans, then Finder is as
    /// quiet as before.
    @Test(arguments: ["return", "esc"]) func theGoToFolderSheetIsWorkedOnLoans(_ closing: String) async throws {
        let n = await press(goTo, "cmd+shift+g", in: finder)
        #expect(text(await tools.call("type", ["text": "/usr"])).hasPrefix("typed 4 characters (restore)"))
        let selectAll = try KeyCombo.parse("cmd+a")
        await desktop.set(menu: [goTo, selectAll])
        _ = await tools.call("key", ["combo": "cmd+a"])
        _ = await tools.call("type", ["text": "/tmp"])
        #expect(text(await tools.call("key", ["combo": .string(closing)])).hasPrefix("key \(closing) (restore)"))
        #expect(text(await tools.call("type", ["text": "a"])).hasPrefix("typed 1 characters (bg)"))
        #expect(await actions(after: n) == [
            .lendType("/usr", pid: 70, window: 51), .lendFocus(selectAll, pid: 70, window: 51), .lendType("/tmp", pid: 70, window: 51),
            .lendFocus(try KeyCombo.parse(closing), pid: 70, window: 51), .backgroundType("a", pid: 70),
        ])
        #expect(await desktop.loans.allSatisfy { $0 == .init(from: 99, to: 70, back: 99) })
    }

    @Test func aReturnTypedInTheGoToFolderSheetClosesItToo() async {
        let n = await press(goTo, "cmd+shift+g", in: finder)
        _ = await tools.call("type", ["text": "/tmp\n"])
        _ = await tools.call("type", ["text": "a"])
        #expect(await actions(after: n) == [.lendType("/tmp\n", pid: 70, window: 51), .backgroundType("a", pid: 70)])
    }

    /// Working in another app meanwhile doesn't leave Finder, or that app, borrowing focus.
    @Test func anotherAppAfterGoToFolderIsTypedInQuietly() async {
        _ = await press(goTo, "cmd+shift+g", in: finder)
        let n = await clickIntoSafari()
        _ = await tools.call("type", ["text": "hi"])
        #expect(await actions(after: n) == [.backgroundType("hi", pid: 41)])
    }

    /// ⌘⇧G is Find Previous elsewhere.
    @Test func commandShiftGOutsideFinderIsAnOrdinaryShortcut() async {
        _ = await clickIntoSafari()
        await desktop.set(menu: [goTo])
        #expect(text(await tools.call("key", ["combo": "cmd+shift+g"])).contains("(ax-menu)"))
        #expect(text(await tools.call("type", ["text": "hi"])).contains("(bg)"))
        #expect(await desktop.loans.isEmpty)
    }

    @Test func otherShortcutsAndOtherAppsNeedNoLoanForTheirMenu() async throws {
        _ = await clickIntoSafari()
        await desktop.set(menu: [try KeyCombo.parse("cmd+r"), try KeyCombo.parse("cmd+shift+t"), try KeyCombo.parse("cmd+t")])
        for combo in ["cmd+r", "cmd+shift+t"] {
            #expect(text(await tools.call("key", ["combo": .string(combo)])).contains("(ax-menu)"))
        }
        await desktop.quiet(app: TargetApp(pid: 44, bundleID: "com.apple.Terminal", window: 9, bounds: safari.bounds), background: .changed)
        _ = await tools.call("click", ["x": 100, "y": 100, "display": 2])
        #expect(text(await tools.call("key", ["combo": "cmd+t"])).contains("(ax-menu)"))
        #expect(await desktop.loans.isEmpty)
    }

    @Test func typingItsFieldShowsStaysInTheBackground() async {
        let n = await clickIntoSafari()
        await desktop.set(field: "", of: 41)
        let out = await tools.call("type", ["text": "hi"])
        #expect(text(out).hasPrefix("typed 2 characters (bg)"))
        #expect(await actions(after: n) == [.backgroundType("hi", pid: 41)])
        #expect(await desktop.fields[41] == "hi")
    }

    /// A return may send the message and clear its field: the window's change still shows it landed.
    @Test func typingThatSentAndClearedItsFieldIsVerifiedByTheScreen() async {
        let n = await clickIntoSafari()
        await desktop.set(field: "", of: 41)
        await desktop.set(staleField: 41)
        #expect(text(await tools.call("type", ["text": "hi\n"])).hasPrefix("typed 3 characters (bg),"))
        #expect(await actions(after: n) == [.backgroundType("hi\n", pid: 41)])
    }

    /// the user works in another window of the app Claude's window belongs to (Chrome on both displays).
    func besideHim() async -> Int {
        let n = await clickIntoSafari()
        await desktop.focus(41)
        await desktop.set(keyWindow: 8, of: 41)
        return n
    }

    @Test func besideHimInTheSameAppEveryInputTakesATurn() async throws {
        let n = await besideHim()
        await desktop.set(menu: [try KeyCombo.parse("cmd+a")])
        #expect(text(await tools.call("type", ["text": "hello world\nhi"])).hasPrefix("typed 14 characters (bg, between the user's keys)"))
        for combo in ["down", "cmd+a"] { #expect(text(await tools.call("key", ["combo": .string(combo)])).contains("(bg, between the user's keys)")) }
        #expect(text(await tools.call("click", ["x": 100, "y": 100, "display": 2])).contains("(bg, between the user's keys)"))
        let taken = await actions(after: n)
        #expect(taken.prefix(3) == [
            .turn([.text("hello wo"), .text("rld"), .key(KeyCombo(keyCode: 36)), .text("hi")], window: 7),
            .turn([.key(try KeyCombo.parse("down"))], window: 7), .turn([.key(try KeyCombo.parse("cmd+a"))], window: 7),
        ])
        guard case .turn(let click, 7)? = taken.last, case .click(_, .left, 1)? = click.first else { Issue.record("no click in a turn"); return }
        #expect(await desktop.loans.isEmpty)
        #expect(quiet.target == safariTarget)
    }

    @Test func typingGoesOnInTheNextTurnWhenHeTypes() async {
        let n = await besideHim()
        await desktop.set(turns: [Turn(given: 1, end: .interrupted), Turn(given: 1, end: .interrupted)])
        #expect(text(await tools.call("type", ["text": "one two three four"])).hasPrefix("typed 18 characters (bg, between the user's keys)"))
        #expect(await actions(after: n) == [
            .turn([.text("one two ")], window: 7), .turn([.text("three fo")], window: 7), .turn([.text("ur")], window: 7),
        ])
    }

    /// Nothing is typed twice: the loan gets only what no turn gave.
    @Test(arguments: [(0, "one two three"), (1, "three")]) func whatATurnCouldntConfirmGoesOnALoan(_ given: Int, _ rest: String) async {
        let n = await besideHim()
        await desktop.set(turns: [Turn(given: given, end: .refused)])
        #expect(text(await tools.call("type", ["text": "one two three"])).hasPrefix("typed 13 characters (restore)"))
        let lent = await actions(after: n).compactMap { if case .lendType(let text, 41, 7) = $0 { text } else { nil } }
        #expect(lent.joined() == rest)
    }

    @Test func aLoanRefusedAfterATurnSaysHowMuchIsTyped() async {
        _ = await besideHim()
        await desktop.set(turns: [Turn(given: 1, end: .refused)])
        await desktop.allow(loans: 0)
        #expect(text(await tools.call("type", ["text": "one two three"])).contains("Typed 8 characters, then lost focus"))
    }

    @Test func typingATurnNeverSawStopsAndTheAppGetsLoansFromThenOn() async {
        let n = await besideHim()
        await desktop.set(turns: [Turn(given: 1, end: .ignored)])
        #expect(text(await tools.call("type", ["text": "one two three"])).contains("typed up to 8 of 13 characters (bg, unverified"))
        _ = await tools.call("type", ["text": "hi"])
        #expect(await actions(after: n) == [.turn([.text("one two ")], window: 7), .lendType("hi", pid: 41, window: 7)])
    }

    /// What opens a menu or another window would take the user's keyboard after the turn.
    @Test func menusNewWindowsAndForegroundInputTakeNoTurn() async {
        let n = await besideHim()
        _ = await tools.call("click", ["x": 100, "y": 100, "display": 2, "button": "right"])
        _ = await tools.call("key", ["combo": "cmd+n"])
        _ = await tools.call("key", ["combo": "down", "foreground": .bool(true)])
        _ = await tools.call("type", ["text": "hi", "foreground": .bool(true)])
        #expect(await !actions(after: n).contains { if case .turn = $0 { true } else { false } })
        #expect(await desktop.loans.count == 3)
    }

    @Test func aRefusedKeyOrClickGoesTheOldWayOnce() async throws {
        let n = await besideHim()
        let refused = Turn(given: 0, end: .refused)
        await desktop.set(turns: [refused, refused])
        #expect(text(await tools.call("key", ["combo": "down"])).contains("(restore)"))
        #expect(text(await tools.call("click", ["x": 100, "y": 100, "display": 2])).contains("(restore)"))
        #expect(await actions(after: n).filter { if case .turn = $0 { false } else { true } }.count == 2)
        #expect(await desktop.loans.count == 2)
        #expect(await desktop.keyWindows[41] == 8)
    }

    /// The first turn of a Gecko window that never held focus gives nothing: it would take a click as only its activation.
    /// A return given in a turn never reaches an address bar, so that is worked on loans, any browser's.
    @Test(arguments: ["cmd+t", "cmd+l"]) func besideHimAnAddressBarTakesNoTurn(_ combo: String) async throws {
        let n = await besideHim()
        _ = await tools.call("key", ["combo": .string(combo)])
        #expect(text(await tools.call("type", ["text": "a.com\n"])).contains("(restore)"))
        #expect(text(await tools.call("type", ["text": "hi"])).contains("(bg, between the user's keys)"))
        #expect(await actions(after: n) == [
            .lendFocus(try KeyCombo.parse(combo), pid: 41, window: 7), .lendFocus(try KeyCombo.parse("cmd+l"), pid: 41, window: 7),
            .lendType("a.com\n", pid: 41, window: 7), .turn([.text("hi")], window: 7),
        ])
    }

    @Test func aGeckoWindowsFirstTurnIsEmptyAndItsAddressBarTakesNone() async throws {
        let zen = TargetApp(pid: 60, bundleID: "app.zen-browser.zen", window: 31, bounds: safari.bounds)
        await twoDisplays()
        await desktop.quiet(app: zen)
        await desktop.focus(60)
        await desktop.set(keyWindow: 8, of: 60)
        _ = await tools.call("click", ["x": 100, "y": 100, "display": 2])
        let n = await desktop.actions.count
        #expect(await desktop.actions.first == .turn([], window: 31))
        #expect(n == 2)
        let open = try KeyCombo.parse("cmd+l")
        _ = await tools.call("key", ["combo": "cmd+l"])
        _ = await tools.call("type", ["text": "a.com\n"])
        #expect(await actions(after: n) == [
            .lendFocus(open, pid: 60, window: 31), .lendFocus(open, pid: 60, window: 31), .lendType("a.com\n", pid: 60, window: 31),
        ])
    }

    @Test func sameAppInClaudesOwnWindowPostsAsBefore() async {
        let n = await clickIntoSafari()
        await desktop.focus(41)
        await desktop.set(keyWindow: 7, of: 41)
        _ = await tools.call("type", ["text": "hi"])
        #expect(await actions(after: n) == [.type("hi")])
    }

    /// Posted keys go to an app's key window: when that isn't Claude's, Claude's window borrows focus instead.
    @Test func aBackgroundAppWhoseKeyWindowIsAnotherLendsClaudesWindowFocus() async {
        let n = await clickIntoSafari()
        await desktop.set(keyWindow: 8, of: 41)
        _ = await tools.call("type", ["text": "hi"])
        #expect(await actions(after: n) == [.lendType("hi", pid: 41, window: 7)])
    }

    /// The new document of Claude's app, on the other display.
    let newWindow = TargetApp(pid: 41, bundleID: "com.apple.Safari", window: 12, bounds: CGRect(x: 100, y: 100, width: 600, height: 400))
    var newTarget: TargetWindow { TargetWindow(newWindow, in: [DisplayToolTests.main, DisplayToolTests.left]) }

    /// Before, ⌘N left the target on the old document: the next typing raised it again and went into it.
    @Test(arguments: [0, 20]) mutating func typingAfterANewWindowGoesIntoItNotTheOldOne(_ appearsAfter: Int) async throws {
        var timing = QuietInput.Timing.brief
        timing.windowWait = .seconds(30)  // A loaded machine may show the window seconds late.
        quiet = QuietInput(timing: timing)
        let n = await clickIntoSafari()
        await desktop.set(keyWindow: 7, of: 41)
        let new = try KeyCombo.parse("cmd+n")
        await desktop.set(menu: [new])
        await desktop.set(opens: newWindow, on: new, after: .milliseconds(appearsAfter))
        #expect(text(await tools.call("key", ["combo": "cmd+n"])).hasPrefix("key cmd+n (ax-menu)"))
        #expect(quiet.target == newTarget)
        #expect(quiet.target?.displayID == 1)
        _ = await tools.call("type", ["text": "hi"])
        #expect(await actions(after: n) == [.menuShortcut(new, pid: 41), .backgroundType("hi", pid: 41)])
        #expect(await desktop.loans.isEmpty)
    }

    @Test(arguments: [("return", false, 99), ("cmd+n", false, 99), ("cmd+n", true, 99), ("cmd+n", false, 41)] as [(String, Bool, Int32)])
    func everyKeyRouteFollowsTheWindowItOpened(_ combo: String, _ foreground: Bool, _ front: Int32) async throws {
        _ = await clickIntoSafari()
        await desktop.focus(front)
        await desktop.set(keyWindow: 7, of: 41)
        await desktop.set(opens: newWindow, on: try KeyCombo.parse(combo))
        _ = await tools.call("key", ["combo": .string(combo), "foreground": .bool(foreground)])
        #expect(quiet.target == newTarget)
    }

    /// The user is in another window of Claude's app: the user's window gets focus back after the loan and never becomes Claude's, but the
    /// one Claude opened does.
    @Test func hisOwnWindowOfTheSameAppNeverBecomesTheTarget() async throws {
        _ = await clickIntoSafari()
        await desktop.focus(41)
        await desktop.set(keyWindow: 8, of: 41)
        for combo in ["down", "cmd+w"] {
            _ = await tools.call("key", ["combo": .string(combo)])
            #expect(quiet.target == safariTarget)
        }
        let new = try KeyCombo.parse("cmd+n")
        await desktop.set(opens: newWindow, on: new)
        _ = await tools.call("key", ["combo": "cmd+n"])
        #expect(quiet.target == newTarget)
        let n = await desktop.actions.count
        _ = await tools.call("type", ["text": "hi"])
        #expect(await actions(after: n) == [.turn([.text("hi")], window: 12)])
    }

    /// Focus names a window the window list doesn't show yet: `refresh` answers with the old one, which stays the target.
    @Test func aFocusedWindowNotOnScreenIsNotFollowed() async throws {
        _ = await clickIntoSafari()
        await desktop.set(keyWindow: 7, of: 41)
        await desktop.set(opens: newWindow, on: try KeyCombo.parse("return"), listed: safari)
        _ = await tools.call("key", ["combo": "return"])
        #expect(quiet.target == safariTarget)
    }

    @Test func aTargetWindowBelongsToTheDisplayHoldingMostOfIt() {
        let straddling = TargetApp(pid: 1, bundleID: nil, window: 2, bounds: CGRect(x: -300, y: 0, width: 400, height: 300))
        #expect(TargetWindow(straddling, in: [DisplayToolTests.main, DisplayToolTests.left]).displayID == 2)
        #expect(TargetWindow(straddling, in: []).displayID == nil)
        #expect(TargetWindow(straddling, in: []).app == straddling)
    }
}

/// ⌘-shortcuts matched to menu items as Accessibility reports their key equivalents.
struct MenuShortcutTests {
    func combo(_ text: String) throws -> KeyCombo { try KeyCombo.parse(text) }

    @Test func modifiersUseAccessibilitysBits() throws {
        #expect(MenuShortcut.modifiers(try combo("cmd+a").flags) == 0)
        #expect(MenuShortcut.modifiers(try combo("cmd+shift+z").flags) == 1)
        #expect(MenuShortcut.modifiers(try combo("cmd+opt+i").flags) == 2)
        #expect(MenuShortcut.modifiers(try combo("cmd+ctrl+f").flags) == 4)
        #expect(MenuShortcut.modifiers(try combo("ctrl+a").flags) == 12)
    }

    @Test func theCharacterMatchesWhateverItsCase() throws {
        #expect(MenuShortcut.matches(try combo("cmd+a"), cmdChar: "A", virtualKey: nil, modifiers: 0))
        #expect(MenuShortcut.matches(try combo("cmd+a"), cmdChar: "a", virtualKey: nil, modifiers: 0))
        #expect(MenuShortcut.matches(try combo("cmd+shift+z"), cmdChar: "Z", virtualKey: nil, modifiers: 1))
        #expect(MenuShortcut.matches(try combo("cmd+,"), cmdChar: ",", virtualKey: nil, modifiers: 0))
    }

    @Test func modifiersMustMatchExactly() throws {
        #expect(!MenuShortcut.matches(try combo("cmd+z"), cmdChar: "Z", virtualKey: nil, modifiers: 1))
        #expect(!MenuShortcut.matches(try combo("cmd+shift+z"), cmdChar: "Z", virtualKey: nil, modifiers: 0))
        #expect(!MenuShortcut.matches(try combo("cmd+c"), cmdChar: "V", virtualKey: nil, modifiers: 0))
    }

    /// An item without a key equivalent may report virtual key 0, which is A's: a character combo never matches by it.
    @Test func aCharacterComboNeverMatchesByVirtualKey() throws {
        #expect(!MenuShortcut.matches(try combo("cmd+a"), cmdChar: nil, virtualKey: 0, modifiers: 0))
    }

    @Test func keysWithoutACharacterMatchByVirtualKey() throws {
        #expect(MenuShortcut.matches(try combo("cmd+left"), cmdChar: nil, virtualKey: 123, modifiers: 0))
        #expect(!MenuShortcut.matches(try combo("cmd+left"), cmdChar: nil, virtualKey: 124, modifiers: 0))
    }

    @Test func onlyCommandShortcutsMatch() throws {
        #expect(!MenuShortcut.matches(try combo("ctrl+a"), cmdChar: "A", virtualKey: nil, modifiers: 12))
    }

    @Test(arguments: [("AXTextField", nil), ("AXTextArea", nil), ("AXComboBox", nil), ("AXTextField", "AXSearchField"), ("AXGroup", "AXSearchField")])
    func textInputsAreFocused(_ role: String, _ subrole: String?) {
        #expect(AXPress.isTextInput(role: role, subrole: subrole))
    }

    @Test(arguments: ["AXButton", "AXWebArea", "AXStaticText", "AXLink"])
    func otherElementsAreNotFocused(_ role: String) {
        #expect(!AXPress.isTextInput(role: role, subrole: nil))
        #expect(!AXPress.isTextInput(role: nil, subrole: nil))
    }
}

/// The window Claude's keys go to once the one it worked in may be gone. Windows as macOS lists them around an Open panel.
struct CurrentWindowTests {
    let content = ListedWindow(pid: 60, number: 77, layer: 0, bounds: CGRect(x: 0, y: 0, width: 1440, height: 900))
    let titleStrip = ListedWindow(pid: 60, number: 80, layer: 0, alpha: 0, bounds: CGRect(x: 0, y: -32, width: 1440, height: 32))
    let sheet = ListedWindow(pid: 60, number: 102, layer: 0, bounds: CGRect(x: 280, y: 226, width: 880, height: 448))
    let other = ListedWindow(pid: 60, number: 90, layer: 0, bounds: CGRect(x: 50, y: 50, width: 600, height: 400))

    func current(_ window: UInt32, _ windows: [ListedWindow], raisable: Set<UInt32> = [77, 90]) -> UInt32? {
        ListedWindow.current(window, of: 60, raisable: raisable, in: windows)?.number
    }

    /// 2026-12-23: keys were aimed at the title strip, and typing failed with "couldn't bring Claude's window forward".
    @Test func aClosedPanelLeavesTheFullScreenWindowNotItsTitleStrip() {
        #expect(current(102, [titleStrip, content]) == 77)
    }

    @Test func aSheetsKeysGoToTheWindowItHangsFrom() {
        #expect(current(102, [sheet, content, other]) == 77)
        // The user is in another window of the same app: Claude's keys must not go there.
        #expect(current(102, [other, sheet, content]) == 77)
    }

    @Test func aWindowStillThereStaysEvenBehindAnother() {
        #expect(current(77, [other, content]) == 77)
    }

    @Test func withoutAccessibilityTheWindowListDecides() {
        #expect(current(102, [sheet, content], raisable: []) == 102)
        #expect(current(5, [content, other], raisable: []) == 77)
    }

    @Test func anotherAppsWindowIsNeverTaken() {
        #expect(current(102, [ListedWindow(pid: 9, number: 102, layer: 0, bounds: content.bounds)]) == nil)
    }
}

/// Which window input at a point belongs to, from the window list.
struct WindowUnderPointTests {
    let screen = CGRect(x: 0, y: 0, width: 1512, height: 982)
    let point = CGPoint(x: 700, y: 500)
    var zen: ListedWindow { ListedWindow(pid: 60, number: 31, layer: 0, bounds: CGRect(x: 0, y: 33, width: 1512, height: 949)) }
    var magnet: ListedWindow { ListedWindow(pid: 88, number: 5, layer: 25, bounds: screen) }

    func target(_ windows: [ListedWindow], at point: CGPoint? = nil, hit: Int32? = 60) -> UInt32? {
        ListedWindow.target(at: point ?? self.point, in: windows, stardive: [7], hit: { hit })?.number
    }

    /// Magnet keeps an invisible window over the whole display at layer 25; Accessibility looks straight through it.
    @Test(arguments: [60, nil] as [Int32?]) func anInvisibleOverlayIsLookedThrough(_ hit: Int32?) {
        #expect(target([magnet, zen], hit: hit) == 31)
    }

    /// The Dock, a palette or a floating panel is really there: input at it must not reach the window it covers.
    @Test func anOverlayAccessibilityFindsAtThePointIsNoWindow() {
        let dock = ListedWindow(pid: 12, number: 6, layer: 20, bounds: screen)
        #expect(target([magnet, dock, zen], hit: 12) == nil)
        #expect(target([magnet, dock, zen], hit: 60) == 31)
    }

    @Test(arguments: [101, 102, 1000]) func anOpenMenuOnTopIsNoWindow(_ layer: Int) {
        let menu = ListedWindow(pid: 60, number: 9, layer: layer, bounds: CGRect(x: 600, y: 400, width: 200, height: 300))
        #expect(target([magnet, menu, zen]) == nil)
        #expect(target([magnet, menu, zen], at: CGPoint(x: 100, y: 100)) == 31)
    }

    @Test func seeThroughWindowsAndStardivesOwnDontCount() {
        #expect(target([ListedWindow(pid: 9, number: 2, layer: 101, alpha: 0.01, bounds: screen), zen]) == 31)
        #expect(target([ListedWindow(pid: 9, number: 2, layer: 0, alpha: 0, bounds: screen), zen]) == 31)
        #expect(target([ListedWindow(pid: 7, number: 2, layer: 1000, bounds: screen), zen]) == 31)
        #expect(target([ListedWindow(pid: 7, number: 2, layer: 0, bounds: screen), zen]) == 31)
    }

    @Test func theTopmostNormalWindowWins() {
        let mail = ListedWindow(pid: 50, number: 40, layer: 0, bounds: CGRect(x: 600, y: 400, width: 300, height: 300))
        #expect(target([magnet, mail, zen]) == 40)
        #expect(target([magnet, mail, zen], at: CGPoint(x: 100, y: 100)) == 31)
        #expect(target([magnet, mail]) == 40)
        #expect(target([magnet, mail], at: CGPoint(x: 100, y: 100)) == nil)
        #expect(target([ListedWindow(pid: 3, number: 1, layer: -20, bounds: screen)]) == nil)
    }
}

/// A loan of the user's pointer or focus falls between the user's bursts and hands focus back to the app the user was in.
struct FocusLoanTests {
    let menu = CGRect(x: 10, y: 10, width: 200, height: 300)

    /// A click that opened a menu or pop-up keeps focus in its app, so the menu is still open for Claude's next click.
    @Test func aMenuTheClickedAppOpenedKeepsFocus() {
        #expect(FocusLoan.menuOpen(by: 41, in: [.init(pid: 41, layer: 101, bounds: menu)]))
        #expect(FocusLoan.menuOpen(by: 41, in: [.init(pid: 41, layer: 0, bounds: menu), .init(pid: 41, layer: 102, bounds: menu)]))
    }

    @Test func normalWindowsOtherAppsMenusAndHiddenOnesDont() {
        #expect(!FocusLoan.menuOpen(by: 41, in: [.init(pid: 41, layer: 0, bounds: menu), .init(pid: 41, layer: 25, bounds: menu)]))
        #expect(!FocusLoan.menuOpen(by: 41, in: [.init(pid: 99, layer: 101, bounds: menu)]))
        #expect(!FocusLoan.menuOpen(by: 41, in: [.init(pid: 41, layer: 101, alpha: 0, bounds: menu)]))
        #expect(!FocusLoan.menuOpen(by: 41, in: [.init(pid: 41, layer: 101, bounds: CGRect(x: 0, y: 0, width: 1, height: 1))]))
        #expect(!FocusLoan.menuOpen(by: nil, in: [.init(pid: 41, layer: 101, bounds: menu)]))
    }

    final class Focus: @unchecked Sendable {
        var pid: Int32?
        var forced = 0
    }

    /// The system's focus: `obeys` apps come forward when asked, others only when forced, each after `lag` looks.
    final class System: FocusSystem, @unchecked Sendable {
        var focused: Int32 = 99
        var keys: [Int32: UInt32] = [41: 7]
        var raisable: Set<UInt32> = [7, 8]
        var obeys = true, yields = true
        var lag = 0
        var pending: (() -> Void)?
        var log: [String] = []

        func settle() {
            guard pending != nil else { return }
            if lag > 0 { lag -= 1 } else { pending?(); pending = nil }
        }
        func hasFocus(_ pid: Int32) -> Bool { settle(); return focused == pid }
        func keyWindow(of pid: Int32) -> UInt32? { settle(); return keys[pid] }
        func activate(_ pid: Int32) { log.append("activate \(pid)"); if obeys { pending = { self.focused = pid } } }
        func forceFrontmost(_ pid: Int32) { log.append("force \(pid)"); if yields { pending = { self.focused = pid } } }
        func raise(_ window: UInt32, of pid: Int32) -> Bool {
            log.append("raise \(window)")
            guard raisable.contains(window) else { return false }
            pending = { self.keys[pid] = window }
            return true
        }
    }

    /// `wait` is long unless the test needs it to run out: a loaded machine sleeps late.
    func take(_ system: System, window: UInt32? = 7, wait: Duration = .seconds(10)) async -> FocusLoan.Taken {
        await FocusLoan.take(41, window: window, within: wait, poll: .milliseconds(1), system)
    }

    /// Input may only follow once the app really has focus: posted sooner, an inactive Zen swallows it.
    @Test func takingFocusReturnsOnlyOnceTheAppHasIt() async {
        let system = System()
        system.lag = 5
        #expect(await take(system) == .focused)
        #expect(system.focused == 41)
        #expect(system.log == ["activate 41"])
    }

    @Test func focusAlreadyThereIsLeftAlone() async {
        let system = System()
        system.focused = 41
        #expect(await take(system) == .focused)
        #expect(system.log.isEmpty)
    }

    @Test func anIgnoredActivationIsForced() async {
        let system = System()
        system.obeys = false
        #expect(await take(system, wait: .milliseconds(30)) == .focused)
        #expect(system.log == ["activate 41", "force 41"])
    }

    @Test func anAppThatNeverComesForwardSaysSo() async {
        let system = System()
        (system.obeys, system.yields) = (false, false)
        #expect(await take(system, wait: .milliseconds(20)) == .refused)
    }

    /// Two windows of one app: the one clicked is brought forward, whether or not the app already has focus.
    @Test(arguments: [41, 99] as [Int32]) func anotherWindowOfTheAppIsRaised(_ focused: Int32) async {
        let system = System()
        system.focused = focused
        #expect(await take(system, window: 8) == .focused)
        #expect(system.keys[41] == 8)
        #expect(system.log.last == "raise 8")
    }

    @Test func aWindowThatCantBeRaisedSaysSo() async {
        let system = System()
        #expect(await take(system, window: 12) == .otherWindow)
        #expect(await take(system, window: nil) == .focused)
    }

    @Test func aRefusedReactivationIsForced() async {
        let focus = Focus()
        focus.pid = 41
        let took = await FocusLoan.confirm(99, within: .milliseconds(60), poll: .milliseconds(10), focused: { focus.pid }) {
            focus.forced += 1
            focus.pid = 99
        }
        #expect(took)
        #expect(focus.forced == 1)
    }

    @Test func aReactivationThatTookIsLeftAlone() async {
        let focus = Focus()
        focus.pid = 99
        let took = await FocusLoan.confirm(99, focused: { focus.pid }) { focus.forced += 1 }
        #expect(took)
        #expect(focus.forced == 0)
    }

    @Test func aReactivationNothingCanForceSaysSo() async {
        let took = await FocusLoan.confirm(99, within: .milliseconds(30), poll: .milliseconds(10), focused: { 41 }) {}
        #expect(!took)
    }

    /// `fronts`: who has focus at each look after `open -g` opened app 41, the user having been in 99. Returns the looks at which
    /// focus was given back.
    func opening(_ fronts: [Int32?], from saved: Int32? = 99) async throws -> [Int] {
        var (look, given) = (0, [Int]())
        try await FocusLoan.watchOpening(from: saved, poll: .milliseconds(1), focused: { fronts[look] }, isOpened: { $0 == 41 },
                                         giveBack: { given.append(look) }, done: { _ in look += 1; return look == fronts.count })
        return given
    }

    /// open_url and open_app: a browser that comes forward for its link gives focus back, whenever it does.
    @Test func anOpenedAppThatComesForwardGivesFocusBackOnce() async throws {
        #expect(try await opening([41, 99, 99]) == [0])
        #expect(try await opening([99, 99, 41, 99]) == [2])
        #expect(try await opening([99, 41, 99, 41, 41]) == [1], "the second time is the user")
    }

    @Test func openingLeavesFocusAloneUnlessTheOpenedAppTookIt() async throws {
        #expect(try await opening([99, 99, 99]).isEmpty)
        #expect(try await opening([99, 55, 55]).isEmpty, "the user switched to another app himself")
        #expect(try await opening([nil, 99]).isEmpty)
        #expect(try await opening([41, 41], from: 41).isEmpty, "the user was in it already")
    }

    @Test func focusGoesBackOnlyToTheAppHeLeftWhenItLostIt() {
        #expect(FocusLoan.shouldRestore(saved: 99, front: 41, stardive: [7], running: true))
        #expect(!FocusLoan.shouldRestore(saved: 99, front: 99, stardive: [7], running: true))
        #expect(!FocusLoan.shouldRestore(saved: 99, front: 41, stardive: [7], running: false))
        #expect(!FocusLoan.shouldRestore(saved: 7, front: 41, stardive: [7], running: true))
        #expect(!FocusLoan.shouldRestore(saved: nil, front: 41, stardive: [7], running: true))
        #expect(FocusLoan.shouldRestore(saved: 99, front: nil, stardive: [7], running: true))
        #expect(!FocusLoan.shouldRestore(saved: 99, front: 7, stardive: [7], running: true), "Stardive's panel is catching the user's words")
    }

    /// Stardive's keys and clicks count in the system's idle clocks too: its own last one must not hold up its next loan.
    @Test func stardivesOwnInputIsNotHisTyping() async throws {
        #expect(PointerLoan.idle(last: 0.02, own: 0.02) == .infinity)
        #expect(PointerLoan.idle(last: 0.02, own: 0.03) == .infinity)
        #expect(PointerLoan.idle(last: 0.05, own: nil) == 0.05)
        #expect(PointerLoan.idle(last: 0.05, own: 0.3) == 0.05, "the user typed after it")
        #expect(PointerLoan.idle(last: 0.2, own: 0.05) == 0.2, "the system didn't count it")
        try await PointerLoan.awaitPause(within: .milliseconds(30), poll: .milliseconds(1)) { PointerLoan.idle(last: 0.02, own: 0.02) }
    }

    @Test func anIdleUserLendsAtOnce() async throws {
        try await PointerLoan.awaitPause(within: .milliseconds(50), poll: .milliseconds(1)) { 10 }
    }

    @Test func theLoanWaitsForAGapInHisTyping() async throws {
        var polls = 0
        try await PointerLoan.awaitPause(within: .seconds(5), poll: .milliseconds(1)) {
            polls += 1
            return polls < 4 ? 0.05 : 0.4
        }
        #expect(polls == 4)
    }

    /// Going ahead mid-burst put the user's keystrokes in Claude's window.
    @Test func aBurstThatNeverPausesIsNeverInterrupted() async {
        let start = ContinuousClock.now
        await #expect(throws: DesktopError.self) {
            try await PointerLoan.awaitPause(within: .milliseconds(40), poll: .milliseconds(5)) { 0.1 }
        }
        #expect(ContinuousClock.now - start >= .milliseconds(40))
    }
}
