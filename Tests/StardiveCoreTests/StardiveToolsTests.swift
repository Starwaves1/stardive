import CoreGraphics
import Foundation
import Testing
@testable import StardiveCore

actor RecordingDesktop: Desktop {
    enum Action: Equatable {
        case click(CGPoint, MouseButton, Int), type(String), key(KeyCombo), scroll(CGPoint, Int, Int)
        case drag(CGPoint, CGPoint), openApp(String), openURL(URL)
        case press(CGPoint), backgroundClick(CGPoint, String, MouseButton = .left, count: Int = 1), backgroundScroll(CGPoint, Int, Int, String)
        case backgroundType(String, pid: Int32), backgroundKey(KeyCombo, pid: Int32)
        case menuShortcut(KeyCombo, pid: Int32), lendFocus(KeyCombo, pid: Int32, window: UInt32? = nil)
        case lendType(String, pid: Int32, window: UInt32? = nil)
        case turn([TurnInput], window: UInt32)
    }
    var actions: [Action] = []
    var screens = [DisplayInfo(id: 1, name: "Built-in Retina Display", frame: CGRect(x: 0, y: 0, width: 1440, height: 900), isMain: true)]
    var frontDisplay: UInt32 = 1
    var windowList: [WindowInfo] = []
    var changes: [String] = []
    var shots: [UInt32] = []
    var frame: FrameSignature?
    func show(_ frame: FrameSignature?) { self.frame = frame }

    func set(displays: [DisplayInfo], front: UInt32) { (screens, frontDisplay) = (displays, front) }
    func set(windows: [WindowInfo]) { windowList = windows }

    func displays() -> [DisplayInfo] { screens }
    func defaultDisplay() -> DisplayInfo { screens.first { $0.id == frontDisplay }! }
    func geometry(display: UInt32) -> ScreenGeometry { ScreenGeometry(display: screens.first { $0.id == display }!.frame) }
    func screenshot(display: UInt32) -> Screenshot {
        shots.append(display)
        return Screenshot(jpeg: Data([0xFF, 0xD8]), geometry: geometry(display: display), signature: frame)
    }
    func windows(app: String?) -> [WindowInfo] { windowList.filter { app == nil || $0.app == app } }
    var settling: Settler.Outcome = .settled(after: 0.12, ignored: 0)
    func settles(_ outcome: Settler.Outcome) { settling = outcome }
    /// How many actions had run when each input was announced.
    var announced: [Int] = []
    var whileStarting: (@Sendable () async -> Void)?
    func onStart(_ hook: @escaping @Sendable () async -> Void) { whileStarting = hook }
    func actionWillStart(display: UInt32) async {
        announced.append(actions.count)
        await whileStarting?()
    }
    var settleCount = 0
    func settle(display: UInt32) -> Settler.Outcome {
        settleCount += 1
        return settling
    }
    /// The part of the display each settle watched: nil for the frontmost window.
    var settleFocus: [CGRect?] = []
    func settle(display: UInt32, focus: CGRect?) -> Settler.Outcome {
        settleFocus.append(focus)
        return settle(display: display)
    }

    struct Wait: Equatable { let display: UInt32, focus: CGRect?, limit: Duration }
    var waits: [Wait] = []
    var waited: AdaptiveWaiter.Outcome = .unchanged(after: 0.5, ignored: 0)
    func waitEnds(_ outcome: AdaptiveWaiter.Outcome) { waited = outcome }
    func waitForChange(display: UInt32, focus: CGRect?, limit: Duration) -> AdaptiveWaiter.Outcome {
        waits.append(Wait(display: display, focus: focus, limit: limit))
        return waited
    }

    func change(window app: String, title: String?, _ change: WindowChange) throws -> WindowInfo {
        guard var window = windowList.first(where: { $0.app == app && (title == nil || $0.title == title) }) else {
            throw DesktopError("no \(app) window")
        }
        switch change {
        case .move(let to):
            window.bounds = DisplayChoice.centred(window.bounds.size, on: to)
            window.display = to.id
            changes.append("move \(app) to \(to.id)")
        case .fullscreen(let on):
            window.fullscreen = on
            changes.append("fullscreen \(app) \(on)")
        }
        return window
    }
    func click(at point: CGPoint, button: MouseButton, count: Int) { actions.append(.click(point, button, count)) }
    /// Runs after each `type`, as the user's hand or voice might arrive while Claude types.
    var afterType: (@Sendable (Int) async -> Void)?
    func onType(_ hook: @escaping @Sendable (Int) async -> Void) { afterType = hook }
    func type(_ text: String) async {
        if let loan {
            actions.append(.lendType(text, pid: loan.pid, window: loan.window))
            fields[loan.pid]? += text
        } else {
            actions.append(.type(text))
        }
        await typed()
    }
    private func typed() async {
        let typed = actions.filter {
            switch $0 {
            case .type, .backgroundType, .lendType: true
            default: false
            }
        }.count
        await afterType?(typed)
    }
    func key(_ combo: KeyCombo) {
        actions.append(loan.map { .lendFocus(combo, pid: $0.pid, window: $0.window) } ?? .key(combo))
        opened(by: combo)
    }
    /// A shortcut that gives another window its app's focus, once that was looked at `afterLooks` times; a focus loan puts the user's window back at its end.
    /// `listed` is what the window list shows for it.
    var opens: (combo: KeyCombo, window: TargetApp, listed: TargetApp, afterLooks: Int)?
    private var opening: (window: TargetApp, listed: TargetApp, looksLeft: Int)?
    func set(opens window: TargetApp, on combo: KeyCombo, afterLooks: Int = 0, listed: TargetApp? = nil) {
        opens = (combo, window, listed ?? window, afterLooks)
    }
    private func opened(by combo: KeyCombo) {
        guard let opens, opens.combo == combo else { return }
        guard opens.afterLooks > 0 else { return show(opens.window, listed: opens.listed) }
        opening = (opens.window, opens.listed, opens.afterLooks)
    }
    private func show(_ window: TargetApp, listed: TargetApp) {
        live[window.window] = .some(listed)
        keyWindows[window.pid] = window.window
    }
    func scroll(at point: CGPoint, dx: Int, dy: Int) { actions.append(.scroll(point, dx, dy)) }
    func drag(from start: CGPoint, to end: CGPoint) { actions.append(.drag(start, end)) }
    func openApp(_ name: String) { actions.append(.openApp(name)) }
    func openURL(_ url: URL) { actions.append(.openURL(url)) }

    /// The quiet routes: by default nothing to press and no app under the point, so every input borrows the pointer.
    var pressesAX = false
    var appUnder: TargetApp?
    var background: BackgroundOutcome = .skipped
    func quiet(press: Bool = false, app: TargetApp? = nil, background: BackgroundOutcome = .skipped) {
        (pressesAX, appUnder, self.background) = (press, app, background)
    }
    func press(at point: CGPoint) -> Bool {
        if pressesAX { actions.append(.press(point)) }
        return pressesAX
    }
    func app(at point: CGPoint) -> TargetApp? { appUnder }
    /// Apps whose windows act as active once asked, by pid.
    var wakes: Set<Int32> = []
    func set(wakes pid: Int32) { wakes.insert(pid) }
    func wake(_ window: TargetApp) -> Bool {
        guard wakes.contains(window.pid) else { return false }
        keyWindows[window.pid] = window.window
        return true
    }
    func backgroundClick(at point: CGPoint, button: MouseButton, count: Int, in app: TargetApp, display: UInt32, probe: Duration) -> BackgroundOutcome {
        actions.append(.backgroundClick(point, app.key, button, count: count))
        return background
    }
    func backgroundScroll(at point: CGPoint, dx: Int, dy: Int, in app: TargetApp, display: UInt32, probe: Duration) -> BackgroundOutcome {
        actions.append(.backgroundScroll(point, dx, dy, app.key))
        return background
    }

    /// Keyboard focus and the windows Claude can aim at: by default the user's app (pid 99) is frontmost.
    var front: Int32? = 99
    func focus(_ pid: Int32?) { front = pid }
    func frontmostPID() -> Int32? { front }
    /// Windows by app name, for open_app and move_window.
    var appWindows: [String: TargetApp] = [:]
    func set(appWindow: TargetApp, named name: String) { appWindows[name] = appWindow }
    func window(ofApp app: String, title: String?) -> TargetApp? { appWindows[app] }
    /// The browser window open_url finds, if any.
    var browserWindow: TargetApp?
    func set(browserWindow: TargetApp?) { self.browserWindow = browserWindow }
    func window(forURL url: URL) -> TargetApp? { browserWindow }
    /// Each app's key window, by pid; unknown when absent.
    var keyWindows: [Int32: UInt32] = [:]
    func set(keyWindow: UInt32, of pid: Int32) { keyWindows[pid] = keyWindow }
    func focusedWindow(of pid: Int32) -> UInt32? {
        if let next = opening, next.window.pid == pid {
            if next.looksLeft == 0 {
                show(next.window, listed: next.listed)
                opening = nil
            } else {
                opening?.looksLeft -= 1
            }
        }
        return keyWindows[pid]
    }
    /// Each app's focused field, by pid, when Accessibility can read it. Typing lands in it unless its app drops posted
    /// typing.
    var fields: [Int32: String] = [:]
    var dropsPostedTyping: Set<Int32> = []
    func set(field: String?, of pid: Int32, dropsPostedTyping drops: Bool = false) {
        fields[pid] = field
        if drops { dropsPostedTyping.insert(pid) } else { dropsPostedTyping.remove(pid) }
    }
    func focusedValue(of pid: Int32) -> String? { fields[pid] }
    /// How a window looks now, by its number; `.some(nil)`: its app quit.
    var live: [UInt32: TargetApp?] = [:]
    func set(window: UInt32, now: TargetApp?) { live[window] = .some(now) }
    func refresh(_ window: TargetApp) -> TargetApp? { live[window.window] ?? window }
    /// ⌘-shortcuts the target app's menus have.
    var menu: [KeyCombo] = []
    func set(menu: [KeyCombo]) { self.menu = menu }
    func backgroundType(_ text: String, to pid: Int32) async -> Bool {
        actions.append(.backgroundType(text, pid: pid))
        if !dropsPostedTyping.contains(pid), !staleField.contains(pid) { fields[pid]? += text }
        await typed()
        return true
    }
    func backgroundKey(_ combo: KeyCombo, to pid: Int32) -> Bool {
        actions.append(.backgroundKey(combo, pid: pid))
        opened(by: combo)
        return true
    }
    func pressMenuShortcut(_ combo: KeyCombo, in pid: Int32) -> Bool {
        guard menu.contains(combo) else { return false }
        actions.append(.menuShortcut(combo, pid: pid))
        opened(by: combo)
        return true
    }
    /// What the window does on screen after typing posted to it: by default it changes, unless its app drops the typing.
    var typingShows: BackgroundOutcome?
    func set(typingShows: BackgroundOutcome?) { self.typingShows = typingShows }
    /// Typing the app takes but Accessibility never shows, as in an inactive Zen.
    var staleField: Set<Int32> = []
    func set(staleField pid: Int32) { staleField.insert(pid) }
    var probes = 0
    func backgroundType(_ text: String, in window: TargetWindow, probe: Duration) async -> BackgroundOutcome {
        probes += 1
        let shows = typingShows ?? (dropsPostedTyping.contains(window.pid) ? .unchanged : .changed)
        if shows != .skipped { _ = await backgroundType(text, to: window.pid) }
        return shows
    }

    /// How the next turns go: each takes at most `given` inputs, then ends so. Without one, every input is given. The action
    /// records what was given.
    var turns: [Turn] = []
    func set(turns: [Turn]) { self.turns = turns }
    func takeTurn(in window: TargetApp, _ inputs: [TurnInput], between: @escaping @Sendable (Int) async throws -> Void) async throws -> Turn {
        let turn = turns.isEmpty ? Turn(given: inputs.count, end: .done) : turns.removeFirst()
        for given in 0..<turn.given where given > 0 { try await between(given) }
        actions.append(.turn(Array(inputs.prefix(turn.given)), window: window.window))
        return turn
    }

    /// The loan running now, and the app that had focus at the start and end of each.
    var loan: (pid: Int32, window: UInt32?)?
    var loans: [Loan] = []
    var loansAllowed = Int.max
    func allow(loans: Int) { loansAllowed = loans }
    struct Loan: Equatable { let from: Int32?, to: Int32, back: Int32? }
    func lendFocus(to pid: Int32, window: UInt32?, _ body: @Sendable () async throws -> Void) async throws {
        if loans.count == loansAllowed { throw DesktopError("couldn't give that app focus for the input") }
        let theirs = front, hisWindow = theirs == pid ? keyWindows[pid] : nil
        (loan, front) = ((pid, window), pid)
        var failure: Error?
        do { try await body() } catch { failure = error }
        loan = nil
        if !(failure is FocusLoan.Lost) {
            front = theirs
            if let hisWindow { keyWindows[pid] = hisWindow }
        }
        loans.append(Loan(from: theirs, to: pid, back: front))
        if let failure { throw failure }
    }
}

final class LogSink: @unchecked Sendable {
    private let lock = NSLock()
    private var _lines: [String] = []
    func write(_ s: String) { lock.withLock { _lines.append(s) } }
    var lines: [String] { lock.withLock { _lines } }
}

struct StardiveToolsTests {
    let desktop = RecordingDesktop()
    let sink = LogSink()
    let overlay = RecordingOverlay()
    var tools: StardiveTools { StardiveTools(desktop: desktop, overlay: overlay, settle: .zero, seen: .testing, log: sink.write) }

    @Test func clickMapsScreenshotPixelsToPointsAndReturnsScreenshot() async {
        let out = await tools.call("click", ["x": 640, "y": 400, "count": 2])
        #expect(!out.isError)
        #expect(await desktop.actions == [.click(CGPoint(x: 720, y: 450), .left, 2)])
        #expect(out.content.contains { $0["type"] == "image" && $0["mimeType"] == "image/jpeg" })
    }

    @Test(arguments: ["click", "type", "key", "scroll"]) func inputToolsOfferForeground(_ name: String) {
        let tool = StardiveTools.definitions.first { $0["name"]?.string == name }
        let schema = tool?["inputSchema"]
        #expect(schema?["properties"]?["foreground"]?["type"] == "boolean")
        #expect(schema?["properties"]?["foreground"]?["description"]?.string?.contains("Set true to force activated foreground input if background delivery didn't take effect") == true)
        #expect(schema?["required"]?.array?.contains("foreground") == false)
    }

    @Test func outOfBoundsClickDoesNothing() async {
        let out = await tools.call("click", ["x": 1280, "y": 10])
        #expect(out.isError)
        #expect(await desktop.actions.isEmpty)
    }

    @Test func typedTextNeverReachesTheLog() async {
        _ = await tools.call("type", ["text": "hunter2 secret"])
        #expect(await desktop.actions == [.type("hunter2 secr"), .type("et")])
        #expect(!sink.lines.joined().contains("hunter2"))
        #expect(!sink.lines.joined().contains("secr"))
        #expect(sink.lines.contains("typed 14 characters, settled in 120 ms"))
    }

    @Test func keyCombosAreParsed() async {
        _ = await tools.call("key", ["combo": "cmd+s"])
        let bad = await tools.call("key", ["combo": "cmd+banana"])
        #expect(bad.isError)
        #expect(await desktop.actions == [.key(KeyCombo(keyCode: 1, flags: .maskCommand))])
    }

    @Test func scrollAndDragMapCoordinates() async {
        _ = await tools.call("scroll", ["x": 640, "y": 400, "direction": "down", "pixels": 320])
        _ = await tools.call("drag", ["from_x": 0, "from_y": 0, "to_x": 128, "to_y": 80])
        #expect(await desktop.actions == [
            .scroll(CGPoint(x: 720, y: 450), 0, -360),
            .drag(.zero, CGPoint(x: 144, y: 90)),
        ])
    }

    @Test func openURLOnlyAllowsWebURLs() async {
        #expect(await tools.call("open_url", ["url": "file:///etc/passwd"]).isError)
        #expect(await tools.call("open_url", ["url": "javascript:alert(1)"]).isError)
        #expect(!(await tools.call("open_url", ["url": "https://example.com/a"]).isError))
        #expect(await desktop.actions == [.openURL(URL(string: "https://example.com/a")!)])
    }

    @Test func unknownToolIsAnError() async {
        #expect(await tools.call("rm_rf", [:]).isError)
    }
}

struct WaitToolTests {
    let desktop = RecordingDesktop()
    let sink = LogSink()
    var tools: StardiveTools { tools(on: desktop) }

    func tools(on desktop: any Desktop) -> StardiveTools {
        StardiveTools(desktop: desktop, overlay: RecordingOverlay(), settle: .zero, seen: .testing, log: sink.write)
    }

    func text(_ out: ToolOutput) -> String { out.content.first?["text"]?.string ?? "" }

    @Test func returnsOnceTheScreenSettlesAndSaysWhen() async {
        await desktop.waitEnds(.settled(after: 0.64, ignored: 0))
        let out = await tools.call("wait", ["ms": 5000])
        #expect(text(out).hasPrefix("wait up to 5000 ms, changed and settled in 640 ms. Screenshot "))
        #expect(out.content.contains { $0["type"] == "image" })
        #expect(await desktop.waits == [.init(display: 1, focus: nil, limit: .seconds(5))])
        #expect(await desktop.settleCount == 0)
        #expect(sink.lines == ["wait up to 5000 ms, changed and settled in 640 ms"])
    }

    @Test(arguments: [(nil, 500), (1, 100), (60_000, 10_000)] as [(Int?, Int)])
    func theLimitIsHalfASecondUnlessGivenAndStaysInRange(_ ms: Int?, _ limit: Int) async {
        _ = await tools.call("wait", ms.map { ["ms": .number(Double($0))] } ?? [:])
        #expect(await desktop.waits.map(\.limit) == [.milliseconds(limit)])
    }

    /// The user's own work beside Claude's window must not end Claude's wait.
    @Test func watchesOnlyTheWindowClaudeWorksIn() async {
        let window = TargetApp(pid: 7, bundleID: "com.apple.TextEdit", window: 70, bounds: CGRect(x: 100, y: 100, width: 600, height: 400))
        await desktop.set(appWindow: window, named: "TextEdit")
        let tools = tools
        _ = await tools.call("open_app", ["name": "TextEdit"])
        _ = await tools.call("wait", ["ms": 300])
        #expect(await desktop.waits.map(\.focus) == [window.bounds])
    }

    @Test func aFixedWaitSleepsItAllWithoutWatching() async {
        await desktop.waitEnds(.settled(after: 0.05, ignored: 0))
        let start = ContinuousClock.now
        let out = await tools.call("wait", ["ms": 150, "fixed": .bool(true)])
        #expect(ContinuousClock.now - start >= .milliseconds(150))
        #expect(text(out).hasPrefix("waited 150 ms. Screenshot "))
        #expect(await desktop.waits.isEmpty)
    }

    /// The fixture desktop has no change signal, like a Mac without Screen Recording.
    @Test func withoutAChangeSignalItWaitsInFullAndSaysSo() async throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(path: "../../fixtures/textedit").standardized
        let tools = tools(on: try FakeDesktop(path: fixture, actionLog: nil))
        let start = ContinuousClock.now
        let out = await tools.call("wait", ["ms": 150])
        #expect(ContinuousClock.now - start >= .milliseconds(150))
        #expect(text(out).hasPrefix("wait up to 150 ms, waited it all (screen-change signal unavailable)."))
        #expect(!out.isError)
    }

    /// The wait is far longer than a busy Mac's delays.
    @Test func stopEndsAWaitAtOnce() async throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(path: "../../fixtures/textedit").standardized
        let fake = try FakeDesktop(path: fixture, actionLog: nil)
        let wait = Task { try await fake.waitForChange(display: 1, focus: nil, limit: .seconds(60)) }
        wait.cancel()
        await #expect(throws: CancellationError.self) { try await wait.value }
    }

    @Test func anUnchangedScreenIsntSentAgain() async {
        await desktop.show(FrameSignature(display: 1, luma: [UInt8](repeating: 9, count: 256 * 160)))
        let tools = tools
        _ = await tools.call("screenshot", [:])
        let out = await tools.call("wait", [:])
        #expect(text(out).hasPrefix("wait up to 500 ms, no change in 500 ms. Screen unchanged on "))
        #expect(!out.content.contains { $0["type"] == "image" })
    }

    @Test func theDefinitionOffersAFixedWait() {
        let tool = StardiveTools.definitions.first { $0["name"]?.string == "wait" }
        #expect(tool?["inputSchema"]?["properties"]?["fixed"]?["type"] == "boolean")
        #expect(tool?["inputSchema"]?["required"]?.array?.isEmpty == true)
    }
}

struct MCPServerTests {
    let server = MCPServer(tools: StardiveTools(desktop: RecordingDesktop(), overlay: RecordingOverlay(), settle: .zero, seen: .testing, log: { _ in }))

    func decode(_ data: Data?) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: try #require(data))
    }

    @Test func initializeEchoesProtocolVersion() async throws {
        let r = try decode(await server.handle(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26"}}"#))
        #expect(r["id"] == 1)
        #expect(r["result"]?["protocolVersion"] == "2025-03-26")
        #expect(r["result"]?["capabilities"]?["tools"] != nil)
    }

    @Test func notificationsGetNoReply() async {
        #expect(await server.handle(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#) == nil)
    }

    @Test func listsAndCallsTools() async throws {
        let list = try decode(await server.handle(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#))
        let names = list["result"]?["tools"]?.array?.compactMap { $0["name"]?.string }
        #expect(names == ["screenshot", "displays", "windows", "move_window", "set_fullscreen", "click", "type", "key", "scroll", "drag", "open_app", "open_url", "wait",
                          "draw_shape", "draw_text", "say", "clear_drawings", "request_connector", "request_claude_code",
                          "memory_list", "memory_read", "memory_write", "memory_append", "memory_move", "memory_delete", "memory_search"])
        let call = try decode(await server.handle(#"{"jsonrpc":"2.0","id":"a","method":"tools/call","params":{"name":"key","arguments":{"combo":"return"}}}"#))
        #expect(call["id"] == "a")
        #expect(call["result"]?["isError"] == .bool(false))
    }

    @Test func unknownMethodIsJSONRPCError() async throws {
        let r = try decode(await server.handle(#"{"jsonrpc":"2.0","id":3,"method":"resources/list"}"#))
        #expect(r["error"]?["code"] == -32601)
    }
}

struct FakeDesktopTests {
    let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(path: "../../fixtures/textedit").standardized

    @Test func advancesOnlyOnMatchingActions() async throws {
        let fake = try FakeDesktop(path: fixture, actionLog: nil)
        await fake.type("too early")
        #expect(await fake.frameIndex == 0)
        await fake.openApp("textedit")
        #expect(await fake.frameIndex == 1)
        await fake.type("hello")
        await fake.key(try KeyCombo.parse("cmd+s"))
        await fake.type("greeting")
        #expect(await fake.frameIndex == 4)
        await fake.click(at: CGPoint(x: 830, y: 310), button: .left, count: 1)
        #expect(await fake.frameIndex == 4)
        await fake.click(at: CGPoint(x: 910, y: 310), button: .left, count: 1)
        #expect(await fake.frameIndex == 5)
        let shot = try await fake.screenshot(display: 1)
        #expect(shot.geometry.imageWidth == 1024)
        #expect(shot.jpeg.starts(with: [0xFF, 0xD8]))
    }

    /// Repeat looks at a frame are the same picture as a first look, each still in the action log, and a new frame is never the old picture.
    @Test func repeatedScreenshotsAreIdenticalAndFollowTheFrame() async throws {
        let log = FileManager.default.temporaryDirectory.appending(path: "stardive-actions-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: log) }
        let fake = try FakeDesktop(path: fixture, actionLog: log)
        let (first, again) = (try await fake.screenshot(display: 1), try await fake.screenshot(display: 1))
        let fresh = try await FakeDesktop(path: fixture, actionLog: nil).screenshot(display: 1)
        for shot in [again, fresh] {
            #expect(shot.jpeg == first.jpeg)
            #expect(shot.signature == first.signature)
            #expect(shot.geometry.imageWidth == first.geometry.imageWidth && shot.geometry.imageHeight == first.geometry.imageHeight)
        }
        await fake.openApp("textedit")
        #expect(try await fake.screenshot(display: 1).jpeg != first.jpeg)
        let entries = try String(contentsOf: log, encoding: .utf8).split(separator: "\n")
        #expect(entries.filter { $0.contains(#""action":"screenshot""#) }.count == 3)
    }
}

extension SeenFrames {
    static var testing: SeenFrames { .inMemory() }
}

struct ToolLogTests {
    @Test func anInputIsAnnouncedBeforeItRunsAndALookIsNot() async {
        let desktop = RecordingDesktop()
        let tools = StardiveTools(desktop: desktop, overlay: RecordingOverlay(), settle: .zero, seen: .testing, log: { _ in })
        _ = await tools.call("screenshot", [:])
        _ = await tools.call("click", ["x": 10, "y": 10])
        _ = await tools.call("wait", ["ms": 100])
        #expect(await desktop.announced == [0])
        #expect(await desktop.actions.count == 1)
    }

    @Test func anEntryIsOneLineWhateverItSays() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "stardive-log-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        let log = StardiveLog(url: url)
        log.write("mcp", "one\ntwo")
        log.write("mcp", "three")
        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
        #expect(lines.count == 2)
        #expect(lines[0].hasSuffix("] one | two"))
    }

    /// Titles hold mail addresses, chat names and page titles; Claude gets them, the log doesn't.
    @Test func windowTitlesStayOutOfTheLog() async {
        let desktop = RecordingDesktop()
        let lines = LogSink()
        await desktop.set(windows: [WindowInfo(app: "Mail", pid: 9, title: "Inbox - 3 unread",
                                               bounds: CGRect(x: 0, y: 0, width: 400, height: 300), display: 1, fullscreen: false)])
        let tools = StardiveTools(desktop: desktop, overlay: RecordingOverlay(), settle: .zero, seen: .testing, log: lines.write)
        let out = await tools.call("windows", [:])
        _ = await tools.call("set_fullscreen", ["app": "Mail", "on": .bool(true)])
        #expect(out.content.first?["text"]?.string?.contains("3 unread") == true)
        #expect(lines.lines == ["listed windows", "changed full screen"])
    }
}
