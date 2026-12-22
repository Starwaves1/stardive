import CoreGraphics
import Foundation
import Testing
@testable import StardiveCore

/// Clicks and scrolls take the quietest route that works and borrow the user's pointer only when an app ignores the rest.
struct QuietInputTests {
    let desktop = RecordingDesktop()
    let overlay = RecordingOverlay()
    let sink = LogSink()
    let quiet = QuietInput()
    let safari = TargetApp(pid: 41, bundleID: "com.apple.Safari", window: 7, bounds: CGRect(x: 0, y: 0, width: 1440, height: 900))
    let notes = TargetApp(pid: 42, bundleID: "com.apple.Notes", window: 8, bounds: CGRect(x: 0, y: 0, width: 1440, height: 900))

    var tools: StardiveTools {
        StardiveTools(desktop: desktop, overlay: overlay, settle: .zero, seen: .testing, quiet: quiet, log: sink.write)
    }

    func text(_ out: ToolOutput) -> String { out.content.first?["text"]?.string ?? "" }

    func clickedPoint() async -> CGPoint? {
        for action in await desktop.actions {
            switch action {
            case .press(let p), .backgroundClick(let p, _, _), .click(let p, _, _): return p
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
    /// Claude is told to check, and that app's next click borrows the pointer straight away.
    @Test func anUnansweredBackgroundClickIsNeverRepeatedAndTheAppIsRemembered() async {
        await desktop.quiet(app: safari, background: .unchanged)
        let first = await tools.call("click", ["x": 100, "y": 100])
        #expect(!first.isError)
        #expect(text(first).contains("(bg, unverified — no visible change; check the screenshot and click again if needed)"))
        let p = await clickedPoint()!
        #expect(await desktop.actions == [.backgroundClick(p, "com.apple.Safari")])
        #expect(sink.lines.contains { $0.hasPrefix("com.apple.Safari showed no change after a background click") })

        let second = await tools.call("click", ["x": 100, "y": 100])
        #expect(text(second).contains("(restore)"))
        #expect(await desktop.actions == [.backgroundClick(p, "com.apple.Safari"), .click(p, .left, 1)])
    }

    @Test func anotherAppStillGetsTheQuietRoute() async {
        await desktop.quiet(app: safari, background: .unchanged)
        _ = await tools.call("click", ["x": 100, "y": 100])
        await desktop.quiet(app: notes, background: .changed)
        let out = await tools.call("click", ["x": 100, "y": 100])
        #expect(text(out).contains("(bg)"))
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

    @Test func aDoubleClickAnAppIgnoredBorrowsThePointer() async {
        await desktop.quiet(app: safari, background: .unchanged)
        _ = await tools.call("click", ["x": 100, "y": 100])
        let out = await tools.call("click", ["x": 100, "y": 100, "count": 2])
        #expect(text(out).contains("(restore)"))
        let p = await clickedPoint()!
        #expect(await desktop.actions == [.backgroundClick(p, "com.apple.Safari"), .click(p, .left, 2)])
    }

    @Test func noAppUnderThePointBorrowsThePointer() async {
        let out = await tools.call("click", ["x": 100, "y": 100])
        #expect(text(out).contains("(restore)"))
        #expect(await desktop.actions.count == 1)
    }

    @Test func aScrollTakesTheBackgroundRouteWhenItWorks() async {
        await desktop.quiet(app: safari, background: .changed)
        let out = await tools.call("scroll", ["x": 100, "y": 100, "direction": "down", "amount": 3])
        #expect(text(out).contains("(bg)"))
        guard case .backgroundScroll(_, 0, -3, "com.apple.Safari")? = await desktop.actions.first else {
            Issue.record("expected a background scroll")
            return
        }
        #expect(await desktop.actions.count == 1)
    }

    @Test func anIgnoredScrollFallsBackAndIsRememberedApartFromClicks() async {
        await desktop.quiet(app: safari, background: .unchanged)
        let out = await tools.call("scroll", ["x": 100, "y": 100, "direction": "up"])
        #expect(text(out).contains("(restore)"))
        let first = await desktop.actions
        #expect(first.count == 2)
        guard case .scroll(_, 0, 5) = first[1] else {
            Issue.record("expected the pointer-borrowing scroll")
            return
        }
        _ = await tools.call("scroll", ["x": 100, "y": 100, "direction": "up"])
        #expect(await desktop.actions.count == 3)

        await desktop.quiet(app: safari, background: .changed)
        let click = await tools.call("click", ["x": 100, "y": 100])
        #expect(text(click).contains("(bg)"))
    }

    @Test func clicksAndScrollsMoveClaudesPointerFirst() async {
        _ = await tools.call("click", ["x": 100, "y": 100])
        let p = await clickedPoint()!
        _ = await tools.call("scroll", ["x": 100, "y": 100, "direction": "down"])
        #expect(await overlay.cursor == [
            .cursorMove(x: p.x, y: p.y, action: .click),
            .cursorMove(x: p.x, y: p.y, action: .scroll),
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
                      "AXDisclosureTriangle", "AXTab", "AXIncrementor"])
    func nativeControlsArePressed(_ role: String) {
        #expect(AXPress.eligible(role: role, actions: ["AXPress"], frame: button, at: point))
    }

    @Test(arguments: ["AXWindow", "AXGroup", "AXScrollArea", "AXWebArea", "AXTextField", "AXTextArea", "AXStaticText", "AXLink"])
    func containersFieldsAndTextAreClicked(_ role: String) {
        #expect(!AXPress.eligible(role: role, actions: ["AXPress"], frame: button, at: point))
    }

    @Test func aControlMustOfferPressAndHoldThePoint() {
        #expect(!AXPress.eligible(role: "AXButton", actions: ["AXShowMenu"], frame: button, at: point))
        #expect(!AXPress.eligible(role: "AXButton", actions: ["AXPress"], frame: button, at: CGPoint(x: 300, y: 300)))
        #expect(!AXPress.eligible(role: "AXButton", actions: ["AXPress"], frame: nil, at: point))
        #expect(!AXPress.eligible(role: nil, actions: ["AXPress"], frame: button, at: point))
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
        #expect(board.apply(.cursorMove(x: 5, y: 6, action: .scroll), hooks(live: true, seen)).error == nil)
        #expect(seen.moves.count == 1)
        #expect(seen.moves.first?.0 == CGPoint(x: 5, y: 6))
        #expect(seen.moves.first?.1 == .scroll)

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

    @Test func onlyClicksScrollsAndGrabsRipple() {
        let ripples = [CursorAction.move, .click, .scroll, .dragStart, .dragEnd].filter(\.ripples)
        #expect(ripples == [.click, .scroll, .dragStart])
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

    @Test func aFrameOfUnknownExtentCounts() {
        var probe = BackgroundProbe(target: 0)
        probe.changed()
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
    let quiet = QuietInput()
    /// Claude's Safari on the DELL (display 2); the user's own app (pid 99) is frontmost on the built-in display.
    let safari = TargetApp(pid: 41, bundleID: "com.apple.Safari", window: 7, bounds: CGRect(x: -1900, y: -100, width: 1200, height: 800))

    var tools: StardiveTools {
        StardiveTools(desktop: desktop, overlay: overlay, settle: .zero, seen: .testing, quiet: quiet, log: sink.write)
    }

    func text(_ out: ToolOutput) -> String { out.content.first?["text"]?.string ?? "" }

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
        await desktop.onType { typed in
            guard typed == 1 else { return }
            await overlay.pause(true)
            Task { try? await Task.sleep(for: .milliseconds(40)); await overlay.pause(false) }
        }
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

    /// Chromium, Electron and Zen drop posted events: an app whose background click showed nothing gets its keys and
    /// typing by lending focus, never posted into the void. Its menus still answer through Accessibility.
    @Test func anAppThatIgnoredABackgroundClickLendsFocusForKeysAndTyping() async throws {
        await twoDisplays()
        await desktop.quiet(app: safari, background: .unchanged)
        _ = await tools.call("click", ["x": 100, "y": 100, "display": 2])
        let n = await desktop.actions.count
        let typed = await tools.call("type", ["text": "hi"])
        #expect(text(typed).hasPrefix("typed 2 characters (restore)"))
        _ = await tools.call("key", ["combo": "return"])
        await desktop.set(menu: [try KeyCombo.parse("cmd+a")])
        _ = await tools.call("key", ["combo": "cmd+a"])
        #expect(await actions(after: n) == [
            .lendType("hi", pid: 41, window: 7), .lendFocus(try KeyCombo.parse("return"), pid: 41, window: 7),
            .menuShortcut(try KeyCombo.parse("cmd+a"), pid: 41),
        ])
    }

    /// Background typing its field never showed is typed again by lending focus, once, and that app lends from then on.
    @Test func typingAFieldDidntShowIsRetypedByLendingFocusAndTheAppIsRemembered() async throws {
        let n = await clickIntoSafari()
        await desktop.set(field: "", of: 41, dropsPostedTyping: true)
        let out = await tools.call("type", ["text": "hi"])
        #expect(!out.isError)
        #expect(text(out).hasPrefix("typed 2 characters (restore)"))
        #expect(await desktop.fields[41] == "hi")
        #expect(sink.lines.contains("com.apple.Safari ignored background typing; lending it focus for keys this session"))
        _ = await tools.call("type", ["text": "yo"])
        _ = await tools.call("key", ["combo": "tab"])
        #expect(await actions(after: n) == [
            .backgroundType("hi", pid: 41), .lendType("hi", pid: 41, window: 7),
            .lendType("yo", pid: 41, window: 7), .lendFocus(try KeyCombo.parse("tab"), pid: 41, window: 7),
        ])
    }

    @Test func typingItsFieldShowsStaysInTheBackground() async {
        let n = await clickIntoSafari()
        await desktop.set(field: "", of: 41)
        let out = await tools.call("type", ["text": "hi"])
        #expect(text(out).hasPrefix("typed 2 characters (bg)"))
        #expect(await actions(after: n) == [.backgroundType("hi", pid: 41)])
        #expect(await desktop.fields[41] == "hi")
    }

    /// Without a readable field, or when the chunk ends in a return that may send and clear it, nothing tells typing
    /// that landed from typing that didn't: it is never typed twice.
    @Test(arguments: [nil, "hi\n"] as [String?])
    func typingThatCantBeCheckedIsNeverTypedTwice(_ text: String?) async {
        let n = await clickIntoSafari()
        await desktop.set(field: text == nil ? nil : "", of: 41, dropsPostedTyping: true)
        _ = await tools.call("type", ["text": .string(text ?? "hi")])
        #expect(await actions(after: n) == [.backgroundType(text ?? "hi", pid: 41)])
    }

    /// the user works in another window of the app Claude's window belongs to (Chrome on both displays): keys go to
    /// Claude's window by lending it focus, never into the user's.
    @Test func sameAppInAnotherWindowLendsClaudesWindowFocus() async throws {
        let n = await clickIntoSafari()
        await desktop.focus(41)
        await desktop.set(keyWindow: 8, of: 41)
        await desktop.set(menu: [try KeyCombo.parse("cmd+a")])
        _ = await tools.call("type", ["text": "hi"])
        _ = await tools.call("key", ["combo": "down"])
        _ = await tools.call("key", ["combo": "cmd+a"])
        #expect(await actions(after: n) == [
            .lendType("hi", pid: 41, window: 7), .lendFocus(try KeyCombo.parse("down"), pid: 41, window: 7),
            .lendFocus(try KeyCombo.parse("cmd+a"), pid: 41, window: 7),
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

    @Test func focusGoesBackOnlyToTheAppHeLeftWhenItLostIt() {
        #expect(FocusLoan.shouldRestore(saved: 99, front: 41, stardive: [7], running: true))
        #expect(!FocusLoan.shouldRestore(saved: 99, front: 99, stardive: [7], running: true))
        #expect(!FocusLoan.shouldRestore(saved: 99, front: 41, stardive: [7], running: false))
        #expect(!FocusLoan.shouldRestore(saved: 7, front: 41, stardive: [7], running: true))
        #expect(!FocusLoan.shouldRestore(saved: nil, front: 41, stardive: [7], running: true))
        #expect(FocusLoan.shouldRestore(saved: 99, front: nil, stardive: [7], running: true))
    }

    @Test func anIdleUserLendsAtOnce() async throws {
        #expect(try await PointerLoan.awaitPause(within: .milliseconds(50), poll: .milliseconds(1)) { 10 })
    }

    @Test func theLoanWaitsForAGapInHisTyping() async throws {
        var polls = 0
        let paused = try await PointerLoan.awaitPause(within: .seconds(5), poll: .milliseconds(1)) {
            polls += 1
            return polls < 4 ? 0.05 : 0.4
        }
        #expect(paused)
        #expect(polls == 4)
    }

    @Test func aBurstThatNeverPausesGoesAheadAtTheDeadline() async throws {
        let start = ContinuousClock.now
        let paused = try await PointerLoan.awaitPause(within: .milliseconds(40), poll: .milliseconds(5)) { 0.1 }
        #expect(!paused)
        #expect(ContinuousClock.now - start >= .milliseconds(40))
    }
}
