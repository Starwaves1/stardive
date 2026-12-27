import AppKit
import Carbon.HIToolbox
import CoreGraphics
import StardiveCore
import ScreenCaptureKit

/// The real displays: ScreenCaptureKit for eyes, CGEvent and Accessibility for hands, Accessibility for windows. Every
/// posted event carries `stardiveEventTag`. Screenshots leave out the reply and cursor windows of the Stardive app
/// `stardivePID`; Claude's drawings stay in. Clicks, scrolls and drags that borrow the user's pointer put it back.
struct LiveDesktop: Desktop {
    let stardivePID: pid_t?
    let changes: ChangeWatcher

    init(stardivePID: pid_t?) {
        self.stardivePID = stardivePID
        changes = ChangeWatcher(stardivePID: stardivePID)
    }

    /// Only changes inside the frontmost window count, when it is on this display; elsewhere a call or a video may
    /// never stop moving.
    func settle(display: UInt32) async -> Settler.Outcome {
        await settle(display: display, focus: nil)
    }

    /// Only changes inside `focus` (Claude's window), else the frontmost window, count.
    func settle(display: UInt32, focus: CGRect?) async -> Settler.Outcome {
        await changes.settle(display: display, focus: Self.cells(of: focus ?? Self.frontWindow()?.bounds, on: display))
    }

    func waitForChange(display: UInt32, focus: CGRect?, limit: Duration) async throws -> AdaptiveWaiter.Outcome {
        try await changes.waitForChange(display: display, focus: Self.cells(of: focus ?? Self.frontWindow()?.bounds, on: display), limit: limit)
    }

    func actionWillStart(display: UInt32) async { await changes.actionWillStart(display: display) }

    func actionSkippedSettle(since start: Date) { changes.actionSkippedSettle(since: start) }

    /// Starts watching the default display before the first action needs it. Without Screen Recording it does nothing, so
    /// starting the MCP server never asks for it.
    func warmUp() async {
        guard CGPreflightScreenCaptureAccess(), let display = try? defaultDisplay() else { return }
        await changes.warmUp(display: display.id)
    }

    /// The settle grid's cells under `window` on `display`, or nil (everything counts) when it isn't there.
    private static func cells(of window: CGRect?, on display: UInt32) -> Set<Int>? {
        let frame = CGDisplayBounds(display)
        guard let r = window?.intersection(frame), !r.isNull, !r.isEmpty else { return nil }
        return DirtyCells.cells(in: [r.offsetBy(dx: -frame.minX, dy: -frame.minY)], source: frame.size)
    }

    func displays() -> [DisplayInfo] {
        let mainHeight = CGDisplayBounds(CGMainDisplayID()).height
        return NSScreen.screens.compactMap { screen in
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { return nil }
            let v = screen.visibleFrame
            return DisplayInfo(id: id, name: screen.localizedName, frame: CGDisplayBounds(id),
                               visibleFrame: CGRect(x: v.minX, y: mainHeight - v.maxY, width: v.width, height: v.height),
                               scale: screen.backingScaleFactor, isMain: id == CGMainDisplayID())
        }
    }

    func defaultDisplay() throws -> DisplayInfo {
        let pointer = CGEvent(source: nil)?.location ?? .zero
        guard let display = DisplayChoice.default(frontWindow: Self.frontWindow()?.bounds, pointer: pointer, in: displays()) else {
            throw DesktopError("no displays found")
        }
        return display
    }

    func geometry(display: UInt32) -> ScreenGeometry {
        ScreenGeometry(display: CGDisplayBounds(display), maxImageWidth: Screenshot.maxWidth)
    }

    func screenshot(display id: UInt32) async throws -> Screenshot {
        let g = geometry(display: id)
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == id }) else {
            throw DesktopError("display \(id) not found (is Screen Recording allowed for Stardive?)")
        }
        let config = SCStreamConfiguration()
        config.width = g.imageWidth
        config.height = g.imageHeight
        config.showsCursor = true
        let image = try await SCScreenshotManager.captureImage(
            contentFilter: SCContentFilter(display: display, excludingWindows: content.windows.filter {
                Replies.isHiddenFromClaude(title: $0.title, ownerPID: $0.owningApplication?.processID, stardivePID: stardivePID)
            }),
            configuration: config
        )
        return Screenshot(jpeg: try ImageEncoding.jpeg(image, width: g.imageWidth, height: g.imageHeight, quality: Screenshot.quality),
                          geometry: g, signature: FrameSignature(image, display: id))
    }

    func windows(app: String?) -> [WindowInfo] {
        let displays = displays()
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.compactMap { w -> WindowInfo? in
            guard w[kCGWindowLayer as String] as? Int == 0, let pid = w[kCGWindowOwnerPID as String] as? pid_t,
                  let dict = w[kCGWindowBounds as String] as? NSDictionary, let bounds = CGRect(dictionaryRepresentation: dict),
                  bounds.width > 1, bounds.height > 1
            else { return nil }
            let owner = w[kCGWindowOwnerName as String] as? String ?? ""
            if let app, owner.lowercased() != app.lowercased() { return nil }
            let title = w[kCGWindowName as String] as? String ?? ""
            let fullscreen = WindowAX.window(pid: pid, title: title).map(WindowAX.isFullscreen) ?? false
            return WindowInfo(app: owner, pid: pid, title: title, bounds: bounds,
                              display: DisplayChoice.holding(bounds, in: displays)?.id, fullscreen: fullscreen)
        }
    }

    func change(window app: String, title: String?, _ change: WindowChange) async throws -> WindowInfo {
        let shown = await self.window(ofApp: app, title: title, within: .zero)
        guard let pid = shown?.pid ?? Self.runningPID(named: app) else { throw DesktopError("\(app) isn't running") }
        // By title first: a minimized window isn't among those shown, and another of the app's would be taken instead.
        guard let window = title.flatMap({ WindowAX.window(pid: pid, titled: $0) }) ?? shown.flatMap({ WindowAX.window(pid: pid, id: $0.window) })
            ?? WindowAX.window(pid: pid, title: title) else {
            throw DesktopError("no \(app) window found")
        }
        switch change {
        case .move(let to):
            if WindowAX.isFullscreen(window) {
                WindowAX.setFullscreen(window, false)
                try await Task.sleep(for: .seconds(1))
            }
            let frame = DisplayChoice.centred(WindowAX.frame(window)?.size ?? to.visibleFrame.size, on: to)
            WindowAX.setFrame(window, frame)
            try await Task.sleep(for: .milliseconds(300))
            if readBack(window, app: app, pid: pid).display != to.id,
               WindowAX.pressMenuItem(pid: pid, where: { $0.hasPrefix("Move to") && $0.localizedCaseInsensitiveContains(to.name) }) {
                try await Task.sleep(for: .milliseconds(600))
            }
            let now = readBack(window, app: app, pid: pid)
            guard now.display == to.id else { throw DesktopError("\(app) stayed on display \(now.display.map(String.init) ?? "?")") }
            return now
        case .fullscreen(let on):
            if !WindowAX.setFullscreen(window, on) {
                _ = WindowAX.pressMenuItem(pid: pid, where: { $0 == (on ? "Enter Full Screen" : "Exit Full Screen") })
            }
            try await Task.sleep(for: .milliseconds(1200))
            let now = readBack(window, app: app, pid: pid)
            guard now.fullscreen == on else { throw DesktopError("\(app) is \(now.fullscreen ? "still" : "not") full screen") }
            return now
        }
    }

    private func readBack(_ window: AXUIElement, app: String, pid: pid_t) -> WindowInfo {
        let frame = WindowAX.frame(window) ?? .zero
        return WindowInfo(app: app, pid: pid, title: WindowAX.title(window), bounds: frame,
                          display: DisplayChoice.holding(frame, in: displays())?.id, fullscreen: WindowAX.isFullscreen(window))
    }

    private static func events(_ button: MouseButton) -> (down: CGEventType, up: CGEventType, button: CGMouseButton) {
        switch button {
        case .left: (.leftMouseDown, .leftMouseUp, .left)
        case .right: (.rightMouseDown, .rightMouseUp, .right)
        case .middle: (.otherMouseDown, .otherMouseUp, .center)
        }
    }

    func click(at point: CGPoint, button: MouseButton, count: Int) async throws {
        let (down, up, cgButton) = Self.events(button)
        try await borrowingPointer(keepingMenusOpen: true) {
            try await focusWindow(at: point)
            try post(mouse: .mouseMoved, at: point, button: cgButton)
            try await Task.sleep(for: Self.dwell)
            for n in 1...count {
                try post(mouse: down, at: point, button: cgButton, clickState: n)
                try post(mouse: up, at: point, button: cgButton, clickState: n)
                try await Task.sleep(for: .milliseconds(40))
            }
        }
    }

    /// Gives the window under `point` focus before a click or drag there. An app may take the press that activates its
    /// window as only that (Gecko does), and handing focus back would then undo the one thing it did. An app that won't
    /// come forward gets the input anyway. Nothing to do under a menu: activating anything would close it.
    private func focusWindow(at point: CGPoint) async throws {
        guard let target = await app(at: point) else { return }
        _ = await FocusLoan.take(target.pid, window: target.window, LiveFocus())
        if let now = await app(at: point), now.window != target.window {
            throw DesktopError(Self.covered)
        }
    }

    fileprivate static let covered = "another window came to the front at that point; take a screenshot and try again"

    /// How long the borrowed pointer rests on its target before the input, so hover-driven UI sees it arrive.
    static let dwell: Duration = .milliseconds(20)

    /// Lends `body` the user's pointer and keyboard focus. Waits while the user physically holds a button and gives up if the user still
    /// does, so the user's own drag or selection is never cut, and does the same for a gap in the user's typing and mouse use. Then puts
    /// the pointer back where the user left it and moves it there once, so hover state at the target clears, and gives focus
    /// back to the app the user was in if the input took it, unless (`keepingMenusOpen`, for a click) the click left a menu of
    /// the app it went to open: reactivating the user's app would close it before Claude's next click. Focus the user took back himself
    /// (`FocusLoan.Lost`) stays where the user put it. Events from `privateSource` never stall the user's mouse.
    private func borrowingPointer(keepingMenusOpen: Bool = false, _ body: () async throws -> Void) async throws {
        let buttons: [CGMouseButton] = [.left, .right, .center]
        try await PointerLoan.awaitRelease {
            buttons.contains { CGEventSource.buttonState(.hidSystemState, button: $0) }
        }
        try await Self.awaitHisPause()
        await Self.opening.stop()
        let saved = CGEvent(source: nil)?.location
        let savedApp = Self.focusedPID()
        var failure: Error?
        do {
            try await body()
            try await Task.sleep(for: .milliseconds(15))
        } catch {
            failure = error
        }
        // A keyboard-only loan never moved it; a needless warp would stall the user's mouse for a moment.
        if let saved, CGEvent(source: nil)?.location != saved {
            CGWarpMouseCursorPosition(saved)
            CGAssociateMouseAndMouseCursorPosition(1)
            try? post(mouse: .mouseMoved, at: saved, button: .left)
        }
        if let lost = failure as? FocusLoan.Lost { throw lost }
        let front = Self.focusedPID()
        if !(keepingMenusOpen && front != savedApp && FocusLoan.menuOpen(by: front, in: Self.listedWindows())) {
            await giveFocusBack(to: savedApp)
        }
        if let failure { throw failure }
    }

    private static func awaitHisPause() async throws {
        try await PointerLoan.awaitPause {
            [CGEventType.keyDown, .leftMouseDown, .rightMouseDown, .mouseMoved, .leftMouseDragged, .rightMouseDragged, .scrollWheel].map {
                PointerLoan.idle(last: CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0), own: OwnInput.age(of: $0))
            }.reduce(HisKeys.shared.idle, min)
        }
    }

    /// Reactivates the app the user was in when a borrowed input left another app frontmost, and makes sure it took: macOS
    /// may refuse an activation asked for by this inactive process, so Accessibility forces it then.
    private func giveFocusBack(to saved: pid_t?) async {
        let app = saved.flatMap { NSRunningApplication(processIdentifier: $0) }
        let stardive = Set([getpid(), stardivePID].compactMap { $0 })
        guard FocusLoan.shouldRestore(saved: saved, front: Self.focusedPID(), stardive: stardive,
                                      running: app.map { !$0.isTerminated } ?? false),
              let app, let saved
        else { return }
        app.activate()
        await FocusLoan.confirm(saved, focused: Self.focusedPID, force: { WindowAX.setFrontmost(pid: saved) })
    }

    /// Every on-screen window, any layer, as the menu check reads them.
    fileprivate static func listedWindows() -> [ListedWindow] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.compactMap { w in
            guard let pid = w[kCGWindowOwnerPID as String] as? pid_t, let layer = w[kCGWindowLayer as String] as? Int,
                  let dict = w[kCGWindowBounds as String] as? NSDictionary, let bounds = CGRect(dictionaryRepresentation: dict)
            else { return nil }
            return ListedWindow(pid: pid, number: w[kCGWindowNumber as String] as? UInt32 ?? 0, layer: layer,
                                alpha: w[kCGWindowAlpha as String] as? Double ?? 1, bounds: bounds)
        }
    }

    /// The app with keyboard focus, asked of Accessibility (live in this window-server-only process, where NSWorkspace's
    /// notifications never arrive), else NSWorkspace.
    static func focusedPID() -> pid_t? {
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, 0.5)
        var value: CFTypeRef?
        if AXUIElementCopyAttributeValue(systemWide, kAXFocusedApplicationAttribute as CFString, &value) == .success,
           let value, CFGetTypeID(value) == AXUIElementGetTypeID() {
            var pid: pid_t = 0
            if AXUIElementGetPid(value as! AXUIElement, &pid) == .success, pid > 0 { return pid }
        }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier
    }

    func frontmostPID() async -> Int32? { Self.focusedPID() }

    private typealias FrontProcess = @convention(c) (UnsafeMutableRawPointer) -> Int32
    private typealias PIDForProcess = @convention(c) (UnsafeRawPointer, UnsafeMutablePointer<pid_t>) -> Int32
    /// Private calls, looked up at run time: without them the user's keys are never rerouted.
    private static let frontProcess: (FrontProcess, PIDForProcess)? = {
        guard let skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY),
              let front = dlsym(skyLight, "_SLPSGetFrontProcess"),
              let pid = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "GetProcessPID") else { return nil }
        return (unsafeBitCast(front, to: FrontProcess.self), unsafeBitCast(pid, to: PIDForProcess.self))
    }()

    /// The frontmost app as the window server has it. Unlike `focusedPID` it stays the user's while a menu, a panel or Spotlight has the
    /// keyboard, and no app is asked.
    static func frontPID() -> pid_t? {
        guard let (frontProcess, pidForProcess) = frontProcess else { return nil }
        var process: UInt64 = 0, pid: pid_t = 0
        guard withUnsafeMutableBytes(of: &process, { frontProcess($0.baseAddress!) }) == 0,
              withUnsafeBytes(of: &process, { pidForProcess($0.baseAddress!, &pid) }) == 0, pid > 0 else { return nil }
        return pid
    }

    func press(at point: CGPoint) async -> Bool {
        guard let hit = Self.hit(at: point), !isStardive(hit.pid) else { return false }
        var element = hit.element
        AXUIElementSetMessagingTimeout(element, 0.5)
        if let role = WindowAX.role(element), AXPress.labels.contains(role), let parent = WindowAX.parent(element) {
            element = parent
        }
        guard AXPress.eligible(role: WindowAX.role(element), actions: WindowAX.actions(element), frame: WindowAX.frame(element), at: point)
        else { return false }
        let opensList = WindowAX.role(element).map(AXPress.listOpeners.contains) ?? false
        // In the app the user is in, a list would take the user's keyboard: a turn finds out in time.
        if opensList, Self.focusedPID() == hit.pid, let there = await app(at: point), Self.keyWindow(of: hit.pid) != there.window { return false }
        Self.rerouteIfMenuOpens(in: hit.pid, isLikely: opensList)
        return AXUIElementPerformAction(element, kAXPressAction as CFString) == .success
    }

    func app(at point: CGPoint) async -> TargetApp? {
        ListedWindow.target(at: point, in: Self.listedWindows(), stardive: Set([getpid(), stardivePID].compactMap { $0 })) {
            Self.hit(at: point)?.pid
        }.map {
            TargetApp(pid: $0.pid, bundleID: NSRunningApplication(processIdentifier: $0.pid)?.bundleIdentifier, window: $0.number, bounds: $0.bounds)
        }
    }

    /// The element Accessibility finds at `point`, and its app: click-through windows don't count.
    private static func hit(at point: CGPoint) -> (element: AXUIElement, pid: pid_t)? {
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, 0.5)
        var hit: AXUIElement?
        var pid: pid_t = 0
        guard AXUIElementCopyElementAtPosition(systemWide, Float(point.x), Float(point.y), &hit) == .success, let hit,
              AXUIElementGetPid(hit, &pid) == .success
        else { return nil }
        return (hit, pid)
    }

    /// Into the window under the point, frontmost or not. The events name that window (field 51) and carry the point
    /// in its own coordinates, read live just before posting so a retiled window never gets a stale point: AppKit and
    /// WebKit then handle them in place, without activating the app or moving the user's pointer. A text input clicked this way
    /// also gets Accessibility focus, so web fields take the typing posted after it.
    func wake(_ window: TargetApp) async -> Bool { await WindowWaker.shared.wake(window) }

    /// A right-click may open a menu, which takes the keyboard for as long as it is open.
    func backgroundClick(at point: CGPoint, button: MouseButton, count: Int, in app: TargetApp, display: UInt32, probe: Duration) async throws -> BackgroundOutcome {
        guard button == .right else {
            return try await postClick(at: point, button: button, count: count, in: app, display: display, probe: probe)
        }
        return try await keepingHisKeys(from: app.pid) {
            if let now = await self.app(at: point), now.window != app.window { throw DesktopError(Self.covered) }
            return try await postClick(at: point, button: button, count: count, in: app, display: display, probe: probe)
        }
    }

    private func postClick(at point: CGPoint, button: MouseButton, count: Int, in app: TargetApp, display: UInt32, probe: Duration) async throws -> BackgroundOutcome {
        guard WindowTarget.available, let live = await self.app(at: point), live.pid == app.pid, !Self.isFilePanel(live) else { return .skipped }
        let frame = CGDisplayBounds(display)
        let target = DirtyCells.cell(at: CGPoint(x: point.x - frame.minX, y: point.y - frame.minY), source: frame.size)
        return try await changes.probe(display: display, focus: Self.cells(of: live.bounds, on: display), target: target, within: probe) {
            if button != .right { Self.rerouteIfMenuOpens(in: live.pid) }
            try await click(in: live, at: point, button: button, count: count)
            if button == .left { Self.focusTextInput(at: point, pid: live.pid) }
        }
    }

    /// The events of a click, posted to `window` alone.
    fileprivate func click(in window: TargetApp, at point: CGPoint, button: MouseButton, count: Int) async throws {
        let (down, up, cgButton) = Self.events(button)
        try WindowTarget.post(mouseEvent(.mouseMoved, at: point, button: .left), window, at: point)
        try await Task.sleep(for: .milliseconds(15))
        for n in 1...max(count, 1) {
            for type in [down, up] {
                try WindowTarget.post(mouseEvent(type, at: point, button: cgButton, clickState: n), window, at: point)
            }
        }
    }

    /// Runs `input`, which may take the keyboard from the app the user is in: `pid`'s app opens a menu or comes forward. What the user types
    /// goes straight to the user's app meanwhile, and for as long as that menu stays open. Where that can't be done, `input` waits for a
    /// gap in the user's typing first.
    private func keepingHisKeys<T>(from pid: pid_t, _ input: () async throws -> T) async throws -> T {
        guard Self.reroute(around: pid) else {
            try await Self.awaitHisPause()
            return try await input()
        }
        defer { Task { await Self.endRerouteOnceMenuCloses(in: pid) } }
        return try await input()
    }

    /// False when the user's keys can't be rerouted, or the user is in `pid`'s app himself.
    private static func reroute(around pid: pid_t) -> Bool { hisApp(besides: pid).map { HisKeys.shared.reroute(to: $0, around: pid) } ?? false }

    /// The app the user is in, unless that is `pid`'s. While Claude's app has a menu open, macOS calls that one the focused app. nil when
    /// something else has the keyboard for a moment, a panel or Spotlight: the user's letters belong there.
    private static func hisApp(besides pid: pid_t) -> pid_t? {
        if let theirs = HisKeys.shared.reroutedTo { return theirs == pid ? nil : theirs }
        guard let theirs = focusedPID(), theirs != pid, theirs == frontPID() else { return nil }
        return theirs
    }

    private static func endRerouteOnceMenuCloses(in pid: pid_t) async {
        // A busy app opens its menu late, and once it closes the keyboard takes a moment to be the user's again. Until then the reroute does
        // no harm: the user's letters go where they would anyway.
        _ = await FocusLoan.holds(within: .seconds(1), poll: .milliseconds(20)) { isMenuOpen(by: pid) }
        var closed = ContinuousClock.now
        while true {
            let isOpen = isMenuOpen(by: pid)
            if isOpen { closed = .now }
            guard KeyReroute.goesOn(menuOpen: isOpen, claudesAppHasKeyboard: focusedPID() == pid, sinceClosed: .now - closed) else { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        try? await Task.sleep(for: .milliseconds(200))
        HisKeys.shared.endReroute()
    }

    /// Before a click that may open a menu. The user's keys are rerouted at once when that is likely, else when one shows, a letter or two
    /// after it took the keyboard.
    private static func rerouteIfMenuOpens(in pid: pid_t, isLikely: Bool = false) {
        guard let theirs = hisApp(besides: pid) else { return }
        let isRerouted = isLikely && HisKeys.shared.reroute(to: theirs, around: pid)
        Task {
            if !isRerouted {
                guard await FocusLoan.holds(within: .seconds(1), poll: .milliseconds(20), { isMenuOpen(by: pid) }),
                      HisKeys.shared.reroute(to: theirs, around: pid) else { return }
            }
            await endRerouteOnceMenuCloses(in: pid)
        }
    }

    static func isMenuOpen(by pid: pid_t) -> Bool { FocusLoan.menuOpen(by: pid, in: listedWindows()) }

    /// Closes the menu `pid`'s app has open.
    static func pressEscape(in pid: pid_t) {
        for isDown in [true, false] {
            guard let event = CGEvent(keyboardEventSource: privateSource(), virtualKey: 53, keyDown: isDown) else { return }
            event.flags = []
            event.setIntegerValueField(.eventSourceUserData, value: stardiveEventTag)
            event.postToPid(pid)
        }
    }

    func backgroundScroll(at point: CGPoint, dx: Int, dy: Int, in app: TargetApp, display: UInt32, probe: Duration) async throws -> BackgroundOutcome {
        guard WindowTarget.available, let live = await self.app(at: point), live.pid == app.pid, !Self.isFilePanel(live) else { return .skipped }
        return try await changes.probe(display: display, focus: Self.cells(of: live.bounds, on: display), target: nil, within: probe) {
            try WindowTarget.post(scrollEvent(at: point, dx: dx, dy: dy), live, at: point)
        }
    }

    /// An Open or Save panel, a sheet or its own window: another process (AppKit's openAndSavePanelService) draws it, so what
    /// is posted to its app never reaches it; only the real pointer does.
    fileprivate static func isFilePanel(_ window: TargetApp) -> Bool {
        let element = WindowAX.window(pid: window.pid, id: window.window) ?? WindowAX.sheet(pid: window.pid, id: window.window)
        return ["open-panel", "save-panel"].contains(element.flatMap(WindowAX.identifier))
    }

    /// Gives the text input at `point` Accessibility focus; anything else is left alone.
    private static func focusTextInput(at point: CGPoint, pid: pid_t) {
        guard let (element, owner) = hit(at: point), owner == pid,
              AXPress.isTextInput(role: WindowAX.role(element), subrole: WindowAX.subrole(element))
        else { return }
        AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    }

    private func isStardive(_ pid: pid_t) -> Bool {
        pid == getpid() || pid == stardivePID
    }

    func type(_ text: String) async throws {
        try await type(text, to: nil)
    }

    func key(_ combo: KeyCombo) async throws {
        try await key(combo, to: nil)
    }

    /// Straight into `pid`'s focused field: the keys never pass through the frontmost app, so the user's keyboard stays the user's.
    func backgroundType(_ text: String, to pid: Int32) async throws -> Bool {
        try await keepingFocus(from: pid, when: Self.endsInReturn(text)) { try await type(text, to: pid) }
        return true
    }

    func backgroundType(_ text: String, in window: TargetWindow, probe: Duration) async throws -> BackgroundOutcome {
        guard let display = window.displayID else { return .skipped }
        return try await changes.probe(display: display, focus: Self.cells(of: window.bounds, on: display), target: nil, within: probe) {
            try await keepingFocus(from: window.pid, when: Self.endsInReturn(text)) { try await type(text, to: window.pid) }
        }
    }

    /// A new tab or window may bring its app forward for a moment (Chrome's ⌘T: 120 ms).
    func backgroundKey(_ combo: KeyCombo, to pid: Int32) async throws -> Bool {
        let mayComeForward = combo.changesWindow || combo == .goToFolder && NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.finder"
        guard mayComeForward else {
            try await keepingFocus(from: pid, when: combo.isReturn) { try await key(combo, to: pid) }
            return true
        }
        try await keepingHisKeys(from: pid) {
            try await keepingFocus(from: pid, when: true) { try await key(combo, to: pid) }
        }
        return true
    }

    private static func endsInReturn(_ text: String) -> Bool { text.last?.isNewline == true }

    /// How long an app gets to come forward by itself after a return posted to it in the background.
    static let selfActivation: Duration = .milliseconds(300)

    /// Runs `post`, input for `pid` alone. After a return or a new window (`mayActivate`) the app may bring itself forward,
    /// as Zen does once its address bar navigates and Chrome does with a new window: focus then goes back to the app the user was in.
    private func keepingFocus(from pid: pid_t, when mayActivate: Bool, _ post: () async throws -> Void) async throws {
        let saved = mayActivate ? Self.focusedPID() : nil
        try await post()
        guard let saved, saved != pid else { return }
        if await FocusLoan.holds(within: Self.selfActivation, poll: .milliseconds(20), { Self.focusedPID() == pid }) {
            await giveFocusBack(to: saved)
        }
    }

    func pressMenuShortcut(_ combo: KeyCombo, in pid: Int32) async -> Bool {
        guard let item = WindowAX.menuItem(pid: pid, where: {
            MenuShortcut.matches(combo, cmdChar: $0.cmdChar, virtualKey: $0.virtualKey, modifiers: $0.modifiers)
        }) else { return false }
        return AXUIElementPerformAction(item, kAXPressAction as CFString) == .success
    }

    /// `pid` takes focus (in `window`, raised and made its key window) for `body`, then the app the user was in gets it
    /// back; when the user was in another window of `pid` itself, that window is raised and made key again. If `body` opened a menu
    /// there, which that would close, it is once the menu closes.
    func lendFocus(to pid: Int32, window: UInt32?, _ body: @Sendable () async throws -> Void) async throws {
        try await borrowingPointer {
            let theirs = Self.focusedPID() == pid ? WindowAX.focusedWindow(pid: pid) : nil
            func giveWindowBack() {
                guard let theirs, let window, WindowAX.id(of: theirs) != window else { return }
                guard Self.isMenuOpen(by: pid) else { return WindowAX.raise(theirs, pid: pid) }
                if let id = WindowAX.id(of: theirs) { Self.raiseOnceMenuCloses(id, over: window, of: pid) }
            }
            do {
                switch await FocusLoan.take(pid, window: window, within: .milliseconds(250), LiveFocus()) {
                case .focused: break
                case .refused: throw DesktopError("couldn't give that app focus for the input")
                case .otherWindow: throw DesktopError("couldn't bring Claude's window forward for the input; click into it first")
                }
                try await body()
                try await Task.sleep(for: Self.dwell)
            } catch {
                if !(error is FocusLoan.Lost) { giveWindowBack() }
                throw error
            }
            giveWindowBack()
        }
    }

    /// Gives the user's window the keyboard back once the menu in `pid`'s app closes, unless the user has moved on himself.
    private static func raiseOnceMenuCloses(_ theirs: UInt32, over claudes: UInt32, of pid: pid_t) {
        Task {
            while isMenuOpen(by: pid) { try? await Task.sleep(for: .milliseconds(50)) }
            guard focusedPID() == pid, keyWindow(of: pid) == claudes, let window = WindowAX.window(pid: pid, id: theirs) else { return }
            WindowAX.raise(window, pid: pid)
        }
    }

    func takeTurn(in window: TargetApp, _ inputs: [TurnInput], between: @escaping @Sendable (Int) async throws -> Void) async throws -> Turn {
        for case .click(let point, _, _) in inputs {
            guard let live = await app(at: point), live.pid == window.pid, !Self.isFilePanel(live) else { return Turn(given: 0, end: .refused) }
        }
        // An input method composes the user's word in the user's window: leaving it would cut the word short.
        guard await Self.hasPlainKeyboard(), Self.turns.begin() else { return Turn(given: 0, end: .refused) }
        let turn = LiveTurn(desktop: self, window: window)
        // In a task of its own: cut short by a cancel, the user's keyboard would stay in Claude's window.
        return try await Task {
            let result: Result<Turn, any Error>
            do {
                let taken = try await KeyTurn.take(turn, inputs, between: between)
                result = turn.closedMenu ? .failure(DesktopError(LiveTurn.openedMenu)) : .success(taken)
            } catch {
                result = .failure(error)
            }
            // What waited goes on from this process: it must not end before that.
            if Self.turns.isLeaving { try? await Task.sleep(for: .milliseconds(50)) }
            Self.turns.end()
            return try result.get()
        }.value
    }

    /// This process ends through here, so never in the middle of a turn.
    static let turns = TurnGate { exit(0) }

    @MainActor private static func hasPlainKeyboard() -> Bool {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let type = TISGetInputSourceProperty(source, kTISPropertyInputSourceType) else { return true }
        return CFEqual(Unmanaged<CFString>.fromOpaque(type).takeUnretainedValue(), kTISTypeKeyboardLayout)
    }

    func focusedWindow(of pid: Int32) async -> UInt32? { Self.keyWindow(of: pid) }

    /// `pid`'s focused window by number, through Accessibility; else its frontmost on-screen normal window. A sheet counts as
    /// the window it hangs from: that is the one that can be raised, and its keys go to the sheet.
    static func keyWindow(of pid: pid_t) -> UInt32? {
        if let element = WindowAX.focusedWindow(pid: pid) {
            let host = WindowAX.role(element) == kAXSheetRole as String ? WindowAX.parent(element) : nil
            if let id = WindowAX.id(of: host ?? element) { return id }
        }
        return windowList().first { $0[kCGWindowOwnerPID as String] as? pid_t == pid }?[kCGWindowNumber as String] as? UInt32
    }

    func focusedValue(of pid: Int32) async -> String? { WindowAX.focusedValue(pid: pid) }

    /// Typing, to `pid` alone or (nil) as the frontmost app would get it. Every character is a key event of its own: apps differ in
    /// what they make of one that carries several.
    private func type(_ text: String, to pid: pid_t?) async throws {
        for step in TypingBurst.split(text) {
            switch step {
            case .burst(let characters):
                for char in characters { try type(char, to: pid) }
                try await Task.sleep(for: TypingBurst.pause)
            case .newline:
                try await key(KeyCombo(keyCode: 36), to: pid)
            }
        }
    }

    fileprivate func type(_ char: Character, to pid: pid_t?) throws {
        let units = Array(String(char).utf16)
        for isDown in [true, false] {
            guard let event = CGEvent(keyboardEventSource: privateSource(), virtualKey: 0, keyDown: isDown) else {
                throw DesktopError("cannot create key event")
            }
            event.flags = []
            event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            tagAndPost(event, to: pid)
        }
    }

    /// To the frontmost app (nil) as a keyboard sends it, modifier keys and all: iPhone Mirroring passes each key on by
    /// itself, and typed the letter of a ⌘A whose ⌘ was only a flag. To one app alone, the flag has always been enough.
    fileprivate func key(_ combo: KeyCombo, to pid: pid_t?) async throws {
        let strokes = pid == nil ? combo.strokes : combo.strokes.filter { !$0.isModifier }
        let events = try strokes.map { stroke in
            guard let event = CGEvent(keyboardEventSource: privateSource(), virtualKey: stroke.keyCode, keyDown: stroke.isDown) else {
                throw DesktopError("cannot create key event")
            }
            event.flags = stroke.flags
            return event
        }
        for (i, event) in events.enumerated() {
            // Never cut short by a cancel: a modifier left down would change the user's next key.
            if i > 0, events.count > 2 { try? await Task.sleep(for: Self.strokeGap) }
            tagAndPost(event, to: pid)
        }
    }

    private static let strokeGap: Duration = .milliseconds(8)

    func scroll(at point: CGPoint, dx: Int, dy: Int) async throws {
        try await borrowingPointer {
            try post(mouse: .mouseMoved, at: point, button: .left)
            try await Task.sleep(for: Self.dwell)
            tagAndPost(try scrollEvent(at: point, dx: dx, dy: dy))
        }
    }

    /// In pixels: every app moves by exactly that much, where a "line" is 10 to 40 points depending on the app.
    private func scrollEvent(at point: CGPoint, dx: Int, dy: Int) throws -> CGEvent {
        guard let event = CGEvent(scrollWheelEvent2Source: privateSource(), units: .pixel, wheelCount: 2,
                                  wheel1: Int32(dy), wheel2: Int32(dx), wheel3: 0)
        else { throw DesktopError("cannot create scroll event") }
        event.location = point
        return event
    }

    func drag(from start: CGPoint, to end: CGPoint) async throws {
        try await borrowingPointer {
            try await focusWindow(at: start)
            try post(mouse: .mouseMoved, at: start, button: .left)
            try await Task.sleep(for: Self.dwell)
            try post(mouse: .leftMouseDown, at: start, button: .left)
            defer { try? post(mouse: .leftMouseUp, at: end, button: .left) }
            for step in 1...12 {
                let t = Double(step) / 12
                let p = CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
                try post(mouse: .leftMouseDragged, at: p, button: .left)
                try await Task.sleep(for: .milliseconds(16))
            }
        }
    }

    /// An app with a window on screen needs no opening: even `open -g` brings a running app forward. Any other is launched
    /// or reopened with `open -g`, and if it comes forward while its window appears, focus goes back to the app the user was in,
    /// once: a second time would be the user. (This process has no AppKit run loop for NSWorkspace's completion handlers; `open`
    /// needs none.)
    func openApp(_ name: String) async throws {
        if await window(ofApp: name, title: nil, within: .zero) != nil { return }
        try await openKeepingFocus(["-g", "-a", name], named: name.lowercased(), failure: "no app named \(name)") { _ in
            await window(ofApp: name, title: nil, within: .zero) != nil
        }
    }

    /// The watch over the last app or link opened, which outlives the call that opened it.
    static let opening = OpeningGuard()

    /// Runs `open` with `arguments`, then waits for the window of the app it opens (`isShown`, given the time so far). If that app,
    /// which goes by `name`, comes forward meanwhile or shortly after, focus goes back. What the user types goes straight to the
    /// user's app until then.
    private func openKeepingFocus(_ arguments: [String], named name: String?, failure: String,
                                  until isShown: @Sendable (Duration) async -> Bool) async throws {
        await Self.opening.stop()
        let saved = Self.focusedPID()
        let isRerouted = Self.reroute(around: name.flatMap(Self.runningPID) ?? 0)
        try await Self.opening.watch(from: saved, focused: { Self.focusedPID() }, isOpened: { pid in
            name.map(Self.names(of: pid).contains) ?? false
        }, giveBack: { await giveFocusBack(to: saved) }, open: {
            guard try Self.open(arguments) else { throw DesktopError(failure) }
        }, until: { elapsed in
            if elapsed >= Self.launchWait { return true }
            return await isShown(elapsed)
        }, end: { if isRerouted { HisKeys.shared.endReroute() } })
    }

    /// How long a cold launch gets to show its first window.
    private static let launchWait: Duration = .milliseconds(2500)

    private static func open(_ arguments: [String]) throws -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    /// Matches the window's owner name, or its app's name, bundle name, file name or executable ("Visual Studio Code"
    /// runs as "Code"), whatever the case. Each pid's app is looked up fresh: this process's NSWorkspace list of running
    /// apps never updates.
    func window(ofApp app: String, title: String?) async -> TargetApp? {
        await window(ofApp: app, title: title, within: Self.launchWait)
    }

    private func window(ofApp app: String, title: String?, within wait: Duration) async -> TargetApp? {
        let wanted = app.lowercased()
        return await firstWindow(title: title, within: wait) { w, names in
            (w[kCGWindowOwnerName as String] as? String)?.lowercased() == wanted || names.contains(wanted)
        }
    }

    /// The URL's handler app, by bundle id.
    func window(forURL url: URL) async -> TargetApp? {
        await window(forURL: url, within: Self.launchWait)
    }

    private func window(forURL url: URL, within wait: Duration) async -> TargetApp? {
        guard let id = Self.handlerID(of: url) else { return nil }
        return await firstWindow(title: nil, within: wait) { _, names in names.contains(id) }
    }

    /// The bundle id, lowercased, of the app that opens `url`.
    private static func handlerID(of url: URL) -> String? {
        NSWorkspace.shared.urlForApplication(toOpen: url).flatMap { Bundle(url: $0)?.bundleIdentifier?.lowercased() }
    }

    /// The frontmost on-screen window `matches` (given the window and its app's lowercased names and bundle id), titled
    /// `title` when given, looking for up to `wait`.
    private func firstWindow(title: String?, within wait: Duration, _ matches: ([String: Any], Set<String>) -> Bool) async -> TargetApp? {
        let deadline = ContinuousClock.now + wait
        while true {
            var names: [pid_t: Set<String>] = [:]
            let mine = Self.windowList().filter { w in
                guard let pid = w[kCGWindowOwnerPID as String] as? pid_t else { return false }
                if names[pid] == nil { names[pid] = Self.names(of: pid) }
                return matches(w, names[pid] ?? [])
            }
            let match = title.flatMap { t in mine.first { $0[kCGWindowName as String] as? String == t } } ?? mine.first
            if let match, let window = target(match) { return window }
            guard ContinuousClock.now < deadline else { return nil }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// A running app by any of its names, for one with no window on screen. An app that quit can linger in this process's
    /// list with pid -1.
    private static func runningPID(named app: String) -> pid_t? {
        NSWorkspace.shared.runningApplications.map(\.processIdentifier).first { $0 > 0 && names(of: $0).contains(app.lowercased()) }
    }

    /// What `pid`'s app goes by, lowercased: its name, bundle name and display name, .app file name, executable, and
    /// bundle id.
    private static func names(of pid: pid_t) -> Set<String> {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return [] }
        let info = app.bundleURL.flatMap { Bundle(url: $0)?.infoDictionary } ?? [:]
        let names: [String?] = [
            app.localizedName, app.bundleIdentifier,
            info["CFBundleName"] as? String, info["CFBundleDisplayName"] as? String,
            app.bundleURL?.deletingPathExtension().lastPathComponent, app.executableURL?.lastPathComponent,
        ]
        return Set(names.compactMap { $0?.lowercased() })
    }

    /// The window keys for `window` go to (`ListedWindow.current`), on screen now; while the app runs with none on screen,
    /// the window as last seen, so keys keep going to that app.
    func refresh(_ window: TargetApp) async -> TargetApp? {
        if let now = ListedWindow.current(window.window, of: window.pid, raisable: WindowAX.windowIDs(pid: window.pid), in: Self.listedWindows()) {
            return TargetApp(pid: now.pid, bundleID: window.bundleID, window: now.number, bounds: now.bounds)
        }
        return kill(window.pid, 0) == 0 ? window : nil
    }

    /// On-screen normal (layer 0) windows, front to back.
    private static func windowList() -> [[String: Any]] {
        (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? [])
            .filter { $0[kCGWindowLayer as String] as? Int == 0 }
    }

    private func target(_ w: [String: Any]) -> TargetApp? {
        guard let pid = w[kCGWindowOwnerPID as String] as? pid_t, !isStardive(pid), let number = w[kCGWindowNumber as String] as? UInt32,
              let dict = w[kCGWindowBounds as String] as? NSDictionary, let bounds = CGRect(dictionaryRepresentation: dict),
              bounds.width > 1, bounds.height > 1
        else { return nil }
        return TargetApp(pid: pid, bundleID: NSRunningApplication(processIdentifier: pid)?.bundleIdentifier, window: number, bounds: bounds)
    }

    /// The frontmost normal window: its owner and global top-left bounds.
    static func frontWindow() -> (pid: pid_t, bounds: CGRect)? {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for window in windows where window[kCGWindowLayer as String] as? Int == 0 {
            guard let pid = window[kCGWindowOwnerPID as String] as? pid_t,
                  let dict = window[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: dict), bounds.width > 1, bounds.height > 1
            else { continue }
            return (pid, bounds)
        }
        return nil
    }

    /// `open -g`: the URL opens in its app without bringing it forward. A browser may come forward all the same: focus then
    /// goes back to the app the user was in, as for `openApp`.
    func openURL(_ url: URL) async throws {
        let browser = Self.handlerID(of: url)
        let before = linkWindow(of: browser)
        try await openKeepingFocus(["-g", url.absoluteString], named: browser, failure: "could not open url") { elapsed in
            LinkWindow.shows(linkWindow(of: browser), before: before, after: elapsed)
        }
    }

    /// The frontmost on-screen window of the app with bundle id `browser` (lowercased).
    private func linkWindow(of browser: String?) -> LinkWindow? {
        guard let browser else { return nil }
        for w in Self.windowList() {
            guard let window = target(w), window.bundleID?.lowercased() == browser else { continue }
            return LinkWindow(number: window.window, title: w[kCGWindowName as String] as? String)
        }
        return nil
    }

    private func post(mouse type: CGEventType, at point: CGPoint, button: CGMouseButton, clickState: Int = 1) throws {
        tagAndPost(try mouseEvent(type, at: point, button: button, clickState: clickState))
    }

    private func mouseEvent(_ type: CGEventType, at point: CGPoint, button: CGMouseButton, clickState: Int = 1) throws -> CGEvent {
        guard let event = CGEvent(mouseEventSource: privateSource(), mouseType: type, mouseCursorPosition: point, mouseButton: button) else {
            throw DesktopError("cannot create mouse event")
        }
        event.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
        event.flags = []
        return event
    }

    /// Tags `event` and posts it to `pid` alone, or (nil) at the HID level as if the user pressed it.
    private func tagAndPost(_ event: CGEvent, to pid: pid_t? = nil) {
        event.setIntegerValueField(.eventSourceUserData, value: stardiveEventTag)
        if let pid { return event.postToPid(pid) }
        event.post(tap: .cghidEventTap)
        OwnInput.posted(event.type)
    }
}

/// When this process last posted each kind of event as if the user had: the system's idle clocks count those as the user's.
enum OwnInput {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var last: [CGEventType: TimeInterval] = [:]

    static func posted(_ type: CGEventType) {
        lock.withLock { last[type] = ProcessInfo.processInfo.systemUptime }
    }

    /// Seconds since the last one of `type`.
    static func age(of type: CGEventType) -> TimeInterval? {
        lock.withLock { last[type] }.map { ProcessInfo.processInfo.systemUptime - $0 }
    }
}

/// Makes a window act as its active app's key window without giving it the user's keyboard. AppKit learns that it became active
/// from an event record the window server sends it; this posts that record to Claude's app alone, so the window server
/// still sends the user's keys to the app the user is in. The app then swallows one click as the one that activated it, so it gets one
/// just outside its window. Measured 2026-12-23 with someone typing throughout: Zen, Chrome, WebKit.
/// Asleep again after `idle`, or an app would go on taking the user's absence for attention (chats marked read). That outlasts a
/// wait for the user's pause and Claude's next step, since falling asleep closes a pop-up list or an address bar Claude just opened.
private actor WindowWaker {
    static let shared = WindowWaker()
    static let idle: Duration = .seconds(30)

    private var awake: TargetApp?
    private var bedtime: Task<Void, Never>?

    func wake(_ window: TargetApp) async -> Bool {
        // The user's own app: nothing to wake, and a record would move the user's keyboard between its windows.
        if LiveDesktop.focusedPID() == window.pid { return LiveDesktop.keyWindow(of: window.pid) == window.window }
        bedtime?.cancel()
        if let awake, awake.pid != window.pid { sleep(awake) }
        // Half awake is asleep: it would go on acting active with nothing to end it.
        guard await rouse(window) else { sleep(window); return false }
        awake = window
        bedtime = Task {
            repeat { try? await Task.sleep(for: Self.idle) } while !Task.isCancelled && FocusLoan.menuOpen(by: window.pid, in: LiveDesktop.listedWindows())
            if !Task.isCancelled { self.sleep(window) }
        }
        return true
    }

    private func rouse(_ window: TargetApp) async -> Bool {
        if Self.isAwake(window) { return true }
        guard WindowTarget.available, EventRecord.activated.post(to: window),
              await FocusLoan.holds(within: .milliseconds(200), poll: .milliseconds(5), { WindowAX.isFrontmost(pid: window.pid) == true })
        else { return false }
        // A native app wakes with the key window it had before, whichever one the record names.
        if !Self.isAwake(window) {
            guard EventRecord.keyWindowDown.post(to: window), EventRecord.keyWindowUp.post(to: window),
                  await FocusLoan.holds(within: .milliseconds(200), poll: .milliseconds(5), { Self.isAwake(window) })
            else { return false }
        }
        try? await Task.sleep(for: .milliseconds(50))
        let outside = CGPoint(x: window.bounds.minX - 1, y: window.bounds.minY - 1)
        for type in [CGEventType.leftMouseDown, .leftMouseUp] {
            guard let event = CGEvent(mouseEventSource: privateSource(), mouseType: type, mouseCursorPosition: outside, mouseButton: .left) else { return false }
            event.setIntegerValueField(.mouseEventClickState, value: 1)
            event.flags = []
            WindowTarget.post(event, window, at: outside)
        }
        try? await Task.sleep(for: .milliseconds(100))
        return true
    }

    private static func isAwake(_ window: TargetApp) -> Bool {
        WindowAX.isFrontmost(pid: window.pid) == true && LiveDesktop.keyWindow(of: window.pid) == window.window
    }

    private func sleep(_ window: TargetApp) {
        awake = nil
        guard LiveDesktop.focusedPID() != window.pid else { return }
        _ = EventRecord.deactivated.post(to: window)
    }
}

/// Event records as the window server sends them to an app whose window comes to or leaves the front, posted to that app
/// alone. The key-window pair is a press and release at no point in the window: it makes the window key and clicks nothing.
private enum EventRecord {
    case activated, deactivated, keyWindowDown, keyWindowUp
    /// As when a click lands in the app: in an active app, the key-window pair does nothing without it.
    case clicked

    private typealias PostRecord = @convention(c) (UnsafeRawPointer, UnsafePointer<UInt8>) -> Int32
    private typealias ProcessForPID = @convention(c) (pid_t, UnsafeMutableRawPointer) -> Int32
    /// Private SkyLight call; looked up at run time so a macOS without it falls back to borrowing focus.
    private static let postRecord: PostRecord? = {
        guard let skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY),
              let symbol = dlsym(skyLight, "SLPSPostEventRecordTo") else { return nil }
        return unsafeBitCast(symbol, to: PostRecord.self)
    }()
    private static let processForPID: ProcessForPID? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "GetProcessForPID") else { return nil }
        return unsafeBitCast(symbol, to: ProcessForPID.self)
    }()

    func post(to window: TargetApp) -> Bool {
        guard let postRecord = Self.postRecord, let processForPID = Self.processForPID else { return false }
        var process: UInt64 = 0
        guard withUnsafeMutableBytes(of: &process, { processForPID(window.pid, $0.baseAddress!) }) == 0 else { return false }
        var record = [UInt8](repeating: 0, count: 0xf8)
        record[0x04] = 0xf8  // its length
        switch self {
        case .activated, .deactivated, .clicked:
            record[0x08] = 0x0d  // NSEvent.EventType.appKitDefined
            record[0x8a] = self == .activated ? 1 : self == .deactivated ? 2 : 9  // its subtype: applicationActivated, applicationDeactivated, mouse activation
        case .keyWindowDown, .keyWindowUp:
            record[0x08] = self == .keyWindowDown ? 1 : 2  // leftMouseDown, leftMouseUp
            record[0x3a] = 0x10
            record.replaceSubrange(0x20..<0x30, with: repeatElement(0xff, count: 16))  // its location: not a number
        }
        withUnsafeBytes(of: window.window.littleEndian) { record.replaceSubrange(0x3c..<0x40, with: $0) }
        return withUnsafeBytes(of: &process) { postRecord($0.baseAddress!, record) } == 0
    }
}

struct LiveFocus: FocusSystem {
    func hasFocus(_ pid: Int32) -> Bool { LiveDesktop.focusedPID() == pid && WindowAX.isFrontmost(pid: pid) != false }
    func keyWindow(of pid: Int32) -> UInt32? { LiveDesktop.keyWindow(of: pid) }
    func activate(_ pid: Int32) {
        if NSRunningApplication(processIdentifier: pid)?.activate() != true { forceFrontmost(pid) }
    }
    func forceFrontmost(_ pid: Int32) { WindowAX.setFrontmost(pid: pid) }
    func raise(_ window: UInt32, of pid: Int32) -> Bool {
        guard let element = WindowAX.window(pid: pid, id: window) else { return false }
        WindowAX.raise(element, pid: pid)
        return true
    }
}

/// A turn between the user's window and Claude's `window`, both of the app the user is in.
private final class LiveTurn: TurnSystem, @unchecked Sendable {
    let desktop: LiveDesktop
    let window: TargetApp
    private let app: AXUIElement
    private var claudes: AXUIElement?
    /// The user's window, and the element the user's app calls its focused window: a sheet, when one hangs from it.
    private var theirs: (window: AXUIElement, focused: AXUIElement, id: UInt32)?
    private var hisField: AXUIElement?
    /// Whether nothing of the user's window was behind Claude's before the turn.
    private var isHisUncovered = false

    init(desktop: LiveDesktop, window: TargetApp) {
        (self.desktop, self.window) = (desktop, window)
        app = AXUIElementCreateApplication(window.pid)
        AXUIElementSetMessagingTimeout(app, 0.1)
    }

    func idle() -> TimeInterval {
        [CGEventType.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp].map {
            PointerLoan.idle(last: CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0), own: OwnInput.age(of: $0))
        }.reduce(HisKeys.shared.idle, min)
    }

    func hold() -> Bool {
        guard let theirs else { return false }
        nonisolated(unsafe) let window = theirs.window
        return HisKeys.shared.hold { [app = self.window, id = theirs.id] in Self.moveKeys(to: window, id, of: app) }
    }
    func release() { HisKeys.shared.release() }
    var waited: TimeInterval? { HisKeys.shared.waited }

    func begin() -> Bool {
        guard !LiveDesktop.turns.isLeaving, LiveDesktop.focusedPID() == window.pid, !LiveDesktop.isMenuOpen(by: window.pid),
              ![CGMouseButton.left, .right, .center].contains(where: { CGEventSource.buttonState(.hidSystemState, button: $0) }),
              let id = LiveDesktop.keyWindow(of: window.pid), id != window.window,
              let focused = WindowAX.focusedWindow(pid: window.pid), let mine = WindowAX.window(pid: window.pid, id: id), let target = WindowAX.window(pid: window.pid, id: window.window)
        else { return false }
        // An app that hangs would keep this turn waiting for seconds.
        for element in [focused, mine, target] { AXUIElementSetMessagingTimeout(element, 0.25) }
        (theirs, hisField, claudes) = ((mine, focused, id), WindowAX.focusedElement(of: app), target)
        isHisUncovered = !isHisCovered
        return true
    }

    private var isHisCovered: Bool {
        let windows = LiveDesktop.listedWindows()
        guard let mine = windows.firstIndex(where: { $0.number == theirs?.id }), let target = windows.firstIndex(where: { $0.number == window.window }) else { return false }
        return target < mine && windows[target].bounds.intersects(windows[mine].bounds)
    }

    /// Gecko's focus follows the main window, not the key one, so it changes first there. That raises the window, as any key typed
    /// in Gecko does anyway; going back raises the user's again. (Telling the app it went inactive and active, as window managers do,
    /// raises nothing, but once hung Zen for a second with its focus left in the wrong window.)
    func moveKeys(to side: KeyTurn.Side) {
        guard let theirs, let claudes else { return }
        Self.moveKeys(to: side == .user ? theirs.window : claudes, side == .user ? theirs.id : window.window, of: window)
    }

    private static func moveKeys(to element: AXUIElement, _ id: UInt32, of app: TargetApp) {
        if app.isGecko { AXUIElementSetAttributeValue(element, kAXMainAttribute as CFString, kCFBooleanTrue) }
        let to = TargetApp(pid: app.pid, bundleID: nil, window: id, bounds: .zero)
        for record in [EventRecord.clicked, .keyWindowDown, .keyWindowUp] { _ = record.post(to: to) }
    }

    /// Asks as little as it can: each question waits for the app's main thread, which is busy with the switch.
    func hasKeys(_ side: KeyTurn.Side) -> Bool {
        guard let theirs, side == .claudes || isClearOfMenu() else { return false }
        if let hisField, (WindowAX.focusedElement(of: app).map { CFEqual($0, hisField) } ?? false) != (side == .user) { return false }
        switch side {
        case .user: return WindowAX.focusedWindow(pid: window.pid).map { CFEqual($0, theirs.focused) } ?? false
        case .claudes: return LiveDesktop.keyWindow(of: window.pid) == window.window
        }
    }

    private var hasClicked = false, isClosingMenu = false
    /// Whether a menu that Claude's click was slow to open had to be closed while the user's window was given back.
    private(set) var closedMenu = false

    /// No menu was open when the turn began, so one that is open now came from Claude's click: it is closed, and the user's window asked
    /// for again once it is gone, since it swallows what the app is asked meanwhile.
    private func isClearOfMenu() -> Bool {
        guard hasClicked else { return true }
        if LiveDesktop.isMenuOpen(by: window.pid) {
            if !isClosingMenu { LiveDesktop.pressEscape(in: window.pid) }
            (isClosingMenu, closedMenu) = (true, true)
            return false
        }
        if isClosingMenu {
            isClosingMenu = false
            moveKeys(to: .user)
        }
        return true
    }

    func forceKeysBack() {
        StardiveLog.shared.write("mcp", "the user's window didn't confirm it has the keyboard back after a turn; raising it")
        if let theirs { WindowAX.raise(theirs.window, pid: window.pid) }
        // The first time may have been lost on a menu that was still closing.
        moveKeys(to: .user)
    }

    /// How long typing gets to show in its field, and what can't be confirmed gets to arrive.
    private static let typingWait: Duration = .milliseconds(100), blindWait: Duration = .milliseconds(40)

    /// A click in a turn that opened a menu of the app the user is in: it would take the user's keys for as long as it is open.
    static let openedMenu = "that opens a menu in the app the user is typing in, which would take the user's keyboard, so it was closed again; retry with foreground: true, or use another way"

    var mayGive: Bool { !IsSecureEventInputEnabled() && !LiveDesktop.turns.isLeaving }

    /// Read right before anything is posted: the user's window may have been asked back meanwhile.
    private var isTooLate: Bool { waited.map { $0 >= KeyTurn.overdue } ?? false }

    func give(_ input: TurnInput) async throws -> TurnGift {
        switch input {
        case .text(let text):
            let field = WindowAX.focusedElement(of: app)
            let before = field.flatMap(WindowAX.caret)
            if isTooLate { return .tooLate }
            for char in text { try desktop.type(char, to: window.pid) }
            guard let field, let before else { break }
            let end = before.location + text.utf16.count
            if await FocusLoan.holds(within: Self.typingWait, poll: .milliseconds(1), { WindowAX.selection(field)?.location == end }) { return .landed }
            // The app may have changed what was typed, but not into nothing.
            return WindowAX.caret(field) != before ? .landed : .ignored
        case .key(let combo):
            if isTooLate { return .tooLate }
            try await desktop.key(combo, to: window.pid)
        case .click(let point, let button, let count):
            guard let live = await desktop.app(at: point), live.pid == window.pid else { throw DesktopError(LiveDesktop.covered) }
            // In Gecko the switch raised Claude's window already, and going back raises the user's.
            let isRaisedByClick = isHisUncovered && !isHisCovered
            if isTooLate { return .tooLate }
            hasClicked = true
            try await desktop.click(in: live, at: point, button: button, count: count)
            // A click raises its window: the user's goes back on top once the app has seen the rest of it.
            if isRaisedByClick, let theirs, await FocusLoan.holds(within: Self.blindWait, poll: .milliseconds(2), { isHisCovered }) {
                try await Task.sleep(for: .milliseconds(10))
                if !LiveDesktop.isMenuOpen(by: window.pid) { AXUIElementPerformAction(theirs.window, kAXRaiseAction as CFString) }
            }
            if await FocusLoan.holds(within: Self.blindWait, poll: .milliseconds(5), { LiveDesktop.isMenuOpen(by: window.pid) }) {
                LiveDesktop.pressEscape(in: window.pid)
                // It fades for some 0.25 s, and until it is gone it swallows whatever the app is asked.
                _ = await FocusLoan.holds(within: .milliseconds(400), poll: .milliseconds(5)) { !LiveDesktop.isMenuOpen(by: window.pid) }
                throw DesktopError(Self.openedMenu)
            }
            return .landed
        }
        try await Task.sleep(for: Self.blindWait)
        return .landed
    }
}

/// Addressing a posted mouse event to one window, so an app that isn't frontmost handles it in place: the window number
/// in field 51 and the point in that window's own top-left coordinates. Without both AppKit sees window 0 and drops it.
enum WindowTarget {
    private typealias SetWindowLocation = @convention(c) (CGEvent, CGPoint) -> Void
    /// Private CoreGraphics call; looked up at run time so a macOS without it falls back to borrowing the pointer.
    private static let setWindowLocation: SetWindowLocation? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGEventSetWindowLocation") else { return nil }
        return unsafeBitCast(symbol, to: SetWindowLocation.self)
    }()
    private static let windowField = CGEventField(rawValue: 51)!

    static var available: Bool { setWindowLocation != nil }

    /// Posts `event` to `window`'s app alone, addressed to that window at `point` (global).
    static func post(_ event: CGEvent, _ window: TargetApp, at point: CGPoint) {
        event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window.window))
        event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(window.window))
        event.setIntegerValueField(windowField, value: Int64(window.window))
        setWindowLocation?(event, CGPoint(x: point.x - window.bounds.minX, y: point.y - window.bounds.minY))
        event.setIntegerValueField(.eventSourceUserData, value: stardiveEventTag)
        event.postToPid(window.pid)
    }
}

/// Lets go of any mouse button or modifier that synthetic events left down. Physically held keys are left alone.
enum InputReset {
    /// Ends any wake a killed session left behind (`WindowWaker`'s own timer died with it): an app that says it is the active
    /// one while the user is in another. The one macOS calls active is the user's, even while a panel over it (Spotlight) has the user's keyboard.
    static func endWakes() {
        Task.detached {
            let theirs = LiveDesktop.focusedPID()
            for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular && !app.isActive && app.processIdentifier != theirs {
                let pid = app.processIdentifier
                guard WindowAX.isFrontmost(pid: pid) == true, let window = LiveDesktop.keyWindow(of: pid), LiveDesktop.focusedPID() != pid else { continue }
                _ = EventRecord.deactivated.post(to: TargetApp(pid: pid, bundleID: nil, window: window, bounds: .zero))
            }
        }
    }

    static func releaseHeld() {
        let buttons: [MouseButton: (CGMouseButton, CGEventType)] = [
            .left: (.left, .leftMouseUp), .right: (.right, .rightMouseUp), .middle: (.center, .otherMouseUp),
        ]
        let physical = Set(buttons.filter { CGEventSource.buttonState(.hidSystemState, button: $0.value.0) }.keys)
        let synthetic = Set(buttons.filter { syntheticallyHeld(button: $0.value.0) }.keys)
        let location = CGEvent(source: nil)?.location ?? .zero
        for button in HeldInput.release(physical: physical, synthetic: synthetic) {
            guard let (cgButton, upType) = buttons[button] else { continue }
            if let event = CGEvent(mouseEventSource: privateSource(), mouseType: upType, mouseCursorPosition: location, mouseButton: cgButton) {
                event.setIntegerValueField(.eventSourceUserData, value: stardiveEventTag)
                event.post(tap: .cghidEventTap)
            }
        }
        let modifierKeys: [CGKeyCode] = [55, 54, 56, 60, 58, 61, 59, 62, 63]
        for key in modifierKeys where CGEventSource.keyState(.combinedSessionState, key: key) && !CGEventSource.keyState(.hidSystemState, key: key) {
            if let event = CGEvent(keyboardEventSource: privateSource(), virtualKey: key, keyDown: false) {
                event.flags = []
                event.setIntegerValueField(.eventSourceUserData, value: stardiveEventTag)
                event.post(tap: .cghidEventTap)
            }
        }
    }

    private static func syntheticallyHeld(button: CGMouseButton) -> Bool {
        CGEventSource.buttonState(.combinedSessionState, button: button) && !CGEventSource.buttonState(.hidSystemState, button: button)
    }
}

/// A source whose modifier state is its own, so keys the user is physically holding (right ⌥ while talking) never merge in.
/// Its events never suppress the user's own mouse afterwards (the default is a 250 ms stall after each synthetic move).
func privateSource() -> CGEventSource? {
    let source = CGEventSource(stateID: .privateState)
    source?.localEventsSuppressionInterval = 0
    return source
}

/// Reading and changing windows through Accessibility.
enum WindowAX {
    static func window(pid: pid_t, title: String?) -> AXUIElement? {
        if let title, let match = window(pid: pid, titled: title) { return match }
        let app = AXUIElementCreateApplication(pid)
        if let main = value(app, kAXMainWindowAttribute) { return (main as! AXUIElement) }
        return windows(of: app).first
    }

    /// `pid`'s window with exactly this title, minimized ones too.
    static func window(pid: pid_t, titled title: String) -> AXUIElement? {
        guard !title.isEmpty else { return nil }
        return windows(of: AXUIElementCreateApplication(pid)).first { self.title($0) == title }
    }

    private static func windows(of app: AXUIElement) -> [AXUIElement] { value(app, kAXWindowsAttribute) as? [AXUIElement] ?? [] }

    static func title(_ element: AXUIElement) -> String { value(element, kAXTitleAttribute) as? String ?? "" }

    static func role(_ element: AXUIElement) -> String? { value(element, kAXRoleAttribute) as? String }

    static func identifier(_ element: AXUIElement) -> String? { value(element, kAXIdentifierAttribute) as? String }

    static func subrole(_ element: AXUIElement) -> String? { value(element, kAXSubroleAttribute) as? String }

    private typealias GetWindow = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    /// Private Accessibility call giving a window element's window number; looked up at run time.
    private static let getWindow: GetWindow? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow") else { return nil }
        return unsafeBitCast(symbol, to: GetWindow.self)
    }()

    /// A window element's window number, as the window list reports it.
    static func id(of window: AXUIElement) -> UInt32? {
        var id: CGWindowID = 0
        guard let getWindow, getWindow(window, &id) == .success, id != 0 else { return nil }
        return id
    }

    /// `pid`'s window numbered `id`.
    static func window(pid: pid_t, id: UInt32) -> AXUIElement? { windows(pid: pid).first { self.id(of: $0) == id } }

    /// `pid`'s windows: not its sheets, nor the hidden title strip of a full-screen one.
    private static func windows(pid: pid_t) -> [AXUIElement] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        return value(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
    }

    static func windowIDs(pid: pid_t) -> Set<UInt32> { Set(windows(pid: pid).compactMap(id)) }

    /// The sheet with window number `id` on one of `pid`'s windows, whichever of them is key.
    static func sheet(pid: pid_t, id: UInt32) -> AXUIElement? {
        for window in windows(pid: pid) {
            let children = value(window, kAXChildrenAttribute) as? [AXUIElement] ?? []
            if let sheet = children.first(where: { role($0) == kAXSheetRole as String && self.id(of: $0) == id }) { return sheet }
        }
        return nil
    }

    static func focusedWindow(pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        guard let window = value(app, kAXFocusedWindowAttribute), CFGetTypeID(window) == AXUIElementGetTypeID() else { return nil }
        return (window as! AXUIElement)
    }

    /// The text of `pid`'s focused element, when it has one Accessibility reads as text.
    static func focusedValue(pid: pid_t) -> String? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        return focusedElement(of: app).flatMap { value($0, kAXValueAttribute) as? String }
    }

    static func focusedElement(of app: AXUIElement) -> AXUIElement? {
        guard let element = value(app, kAXFocusedUIElementAttribute), CFGetTypeID(element) == AXUIElementGetTypeID() else { return nil }
        return (element as! AXUIElement)
    }

    /// Where typing goes in a text field and how long its text is; nil when it doesn't say.
    struct Caret: Equatable {
        let location: Int
        let length: Int
    }

    static func caret(_ field: AXUIElement) -> Caret? {
        guard let selection = selection(field), let length = value(field, kAXNumberOfCharactersAttribute) as? Int else { return nil }
        return Caret(location: selection.location, length: length)
    }

    static func selection(_ field: AXUIElement) -> CFRange? {
        var range = CFRange()
        guard let selected = value(field, kAXSelectedTextRangeAttribute), CFGetTypeID(selected) == AXValueGetTypeID(),
              AXValueGetValue(selected as! AXValue, .cfRange, &range) else { return nil }
        return range
    }

    /// Makes `window` its app's front, main and focused window.
    static func raise(_ window: AXUIElement, pid: pid_t) {
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(AXUIElementCreateApplication(pid), kAXFocusedWindowAttribute as CFString, window)
    }

    /// Whether `pid`'s app says it is the active one; nil when it doesn't answer.
    static func isFrontmost(pid: pid_t) -> Bool? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        return value(app, kAXFrontmostAttribute) as? Bool
    }

    /// Brings `pid` forward through Accessibility, for when NSRunningApplication.activate is refused.
    static func setFrontmost(pid: pid_t) {
        AXUIElementSetAttributeValue(AXUIElementCreateApplication(pid), kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    }

    /// A menu item's key equivalent as Accessibility reports it.
    struct Shortcut {
        let cmdChar: String?
        let virtualKey: Int?
        let modifiers: Int
    }

    private static let menuItemAttributes = [
        kAXRoleAttribute, kAXEnabledAttribute, kAXMenuItemCmdCharAttribute, kAXMenuItemCmdVirtualKeyAttribute,
        kAXMenuItemCmdModifiersAttribute, kAXChildrenAttribute,
    ]

    /// The first enabled menu item, anywhere in `pid`'s menu bar (submenus included), whose shortcut matches.
    static func menuItem(pid: pid_t, where matches: (Shortcut) -> Bool) -> AXUIElement? {
        // On the system-wide element this sets every element's timeout: a hung app costs half a second, not six.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.5)
        guard let bar = value(AXUIElementCreateApplication(pid), kAXMenuBarAttribute) else { return nil }
        // Breadth-first, bounded: a History or Bookmarks menu can hold thousands of items.
        var queue: [(AXUIElement, Int)] = children(bar as! AXUIElement).map { ($0, 0) }
        var next = 0
        while next < queue.count, next < 3000 {
            let (element, depth) = queue[next]
            next += 1
            let item = values(element, menuItemAttributes)
            let cmdChar = item[kAXMenuItemCmdCharAttribute], virtualKey = item[kAXMenuItemCmdVirtualKeyAttribute]
            if item[kAXRoleAttribute] as? String == kAXMenuItemRole as String,
               item[kAXEnabledAttribute] as? Bool != false,
               cmdChar != nil || virtualKey != nil {
                let shortcut = Shortcut(cmdChar: cmdChar as? String, virtualKey: virtualKey as? Int,
                                        modifiers: item[kAXMenuItemCmdModifiersAttribute] as? Int ?? 0)
                if matches(shortcut) { return element }
            }
            if depth < 4 { queue += (item[kAXChildrenAttribute] as? [AXUIElement] ?? []).map { ($0, depth + 1) } }
        }
        return nil
    }

    static func parent(_ element: AXUIElement) -> AXUIElement? {
        value(element, kAXParentAttribute).map { $0 as! AXUIElement }
    }

    static func actions(_ element: AXUIElement) -> [String] {
        var names: CFArray?
        guard AXUIElementCopyActionNames(element, &names) == .success else { return [] }
        return names as? [String] ?? []
    }

    static func isFullscreen(_ window: AXUIElement) -> Bool { value(window, "AXFullScreen") as? Bool ?? false }

    @discardableResult
    static func setFullscreen(_ window: AXUIElement, _ on: Bool) -> Bool {
        AXUIElementSetAttributeValue(window, "AXFullScreen" as CFString, on as CFBoolean) == .success
    }

    static func frame(_ window: AXUIElement) -> CGRect? {
        guard let p = value(window, kAXPositionAttribute), let s = value(window, kAXSizeAttribute) else { return nil }
        var origin = CGPoint.zero, size = CGSize.zero
        AXValueGetValue(p as! AXValue, .cgPoint, &origin)
        AXValueGetValue(s as! AXValue, .cgSize, &size)
        return CGRect(origin: origin, size: size)
    }

    static func setFrame(_ window: AXUIElement, _ frame: CGRect) {
        var origin = frame.origin, size = frame.size
        guard let p = AXValueCreate(.cgPoint, &origin), let s = AXValueCreate(.cgSize, &size) else { return }
        AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, p)
        AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, s)
        AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, p)
    }

    /// Presses the first menu-bar item (two levels deep) whose title matches.
    static func pressMenuItem(pid: pid_t, where matches: (String) -> Bool) -> Bool {
        guard let bar = value(AXUIElementCreateApplication(pid), kAXMenuBarAttribute) else { return false }
        for top in children(bar as! AXUIElement) {
            for menu in children(top) {
                for item in children(menu) where matches(title(item)) {
                    return AXUIElementPerformAction(item, kAXPressAction as CFString) == .success
                }
            }
        }
        return false
    }

    private static func children(_ element: AXUIElement) -> [AXUIElement] {
        value(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
    }

    private static func value(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var result: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, attribute as CFString, &result) == .success ? result : nil
    }

    /// What `value` gives for each of `attributes`, in one message to the app instead of one each.
    private static func values(_ element: AXUIElement, _ attributes: [String]) -> [String: CFTypeRef] {
        var copied: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, attributes as CFArray, [], &copied) == .success,
              let slots = copied as? [CFTypeRef], slots.count == attributes.count else {
            return attributes.reduce(into: [:]) { $0[$1] = value(element, $1) }
        }
        return zip(attributes, slots).reduce(into: [:]) { if !isMissing($1.1) { $0[$1.0] = $1.1 } }
    }

    /// Whether a slot of a multiple-attribute read stands for an attribute the element couldn't give: null, or the error wrapped in an AXValue.
    private static func isMissing(_ slot: CFTypeRef) -> Bool {
        let type = CFGetTypeID(slot)
        return type == CFNullGetTypeID() || type == AXValueGetTypeID() && AXValueGetType(slot as! AXValue) == .axError
    }
}

/// Watches one display through a tiny ScreenCaptureKit stream. SCK delivers a `.complete` frame only when something
/// changed, with dirty rects saying where; no pixels are compared. The stream stays warm through a task, keeping the
/// last 2 s of dirty cells so animation can be told from an action's effect, and stops after a minute unused.
final class ChangeWatcher: NSObject, SCStreamOutput, @unchecked Sendable {
    static let idle: Duration = .seconds(60)

    private let lock = NSLock()
    private let stardivePID: pid_t?
    /// The Stardive app, once found. It outlives this watcher, so it is never looked up again.
    private var stardive: SCRunningApplication?
    private let queue = DispatchQueue(label: "stardive.settle")
    /// Every start and stop of the stream goes through here, so an action that comes during `warmUp` shares its stream.
    private let switching = SerialWork()
    private var capture: SCStream?
    private var display: UInt32?
    /// The last frame, to compare the next one with; nil until a stream's first frame.
    private var last: [UInt8]?
    /// When the stream delivered its first frame.
    private var primedAt: Date?
    private var uses = 0
    private var history = AnimationHistory()
    private var settler: Settler?
    /// A background input being checked for an effect; its frames stay out of the animation history.
    private var probing: BackgroundProbe?
    private var started = Date()
    /// A `wait` under way and when it began; its frames stay out of the animation history, like a settle's.
    private var waiting: (waiter: AdaptiveWaiter, since: Date)?
    private var lastError: String?
    /// Why the change stream couldn't start, if it couldn't.
    var failure: String? { lock.withLock { lastError } }

    init(stardivePID: pid_t?) {
        self.stardivePID = stardivePID
    }

    /// How long a fresh stream watches before an action: enough for three frames of a 10 fps spinner.
    static let baseline: TimeInterval = 0.3

    /// Starts the stream ahead of the first action, unless one already did. A failure is left for that action to retry.
    func warmUp(display id: UInt32) async {
        do {
            try await switching.run { [self] in
                guard lock.withLock({ capture == nil }) else { return }
                try await watch(id)
                stopWhenIdle()
            }
        } catch {
            StardiveLog.shared.write("mcp", "settle stream didn't warm up: \(error)")
        }
    }

    /// Before an action on `id`: what moves by itself there is known, and frames from here on are the action's own.
    func actionWillStart(display id: UInt32) async {
        guard (try? await watchRetrying(id)) != nil else { return }
        // The last action failed before its settle, so nothing was recorded since: watch afresh.
        lock.withLock {
            guard history.isFrozen else { return }
            history.clear()
            if last != nil { primedAt = Date() }
        }
        if await primed(), let primedAt = lock.withLock({ primedAt }) {
            let left = Self.baseline - Date().timeIntervalSince(primedAt)
            if left > 0 { try? await Task.sleep(for: .seconds(left)) }
        }
        lock.withLock { history.freeze(at: Date()) }
    }

    /// Frames since `start`, and its late effects, belong to an action no settle will follow.
    func actionSkippedSettle(since start: Date) {
        lock.withLock { history.skippedSettle(since: start, at: Date()) }
    }

    /// Waits for a fresh stream's first frame, which is its baseline and not a change.
    private func primed() async -> Bool {
        let deadline = ContinuousClock.now + .milliseconds(300)
        while lock.withLock({ primedAt == nil }) {
            guard ContinuousClock.now < deadline, !Task.isCancelled else { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    func settle(display id: UInt32, focus: Set<Int>?) async -> Settler.Outcome {
        do {
            try await watchRetrying(id)
        } catch {
            lock.withLock { lastError = "\(error)" }
            StardiveLog.shared.write("mcp", "settle stream unavailable, using the minimum wait: \(error)")
            try? await Task.sleep(for: .seconds(Settler.fallback))
            return .unavailable("\(error)")
        }
        let start = Date()
        lock.withLock {
            let before = history.actionStarted(at: start)
            settler = Settler(before: before, focus: focus)
            started = start
        }
        while true {
            let outcome = lock.withLock { settler?.outcome(at: Date().timeIntervalSince(start)) ?? .waiting }
            if outcome != .waiting {
                let ended = lock.withLock { () -> Settler? in
                    defer { settler = nil }
                    if let settler { history.settled(settler, outcome, at: Date()) }
                    return settler
                }
                if case .stillChanging = outcome, let ended { StardiveLog.shared.write("mcp", ended.capReport) }
                stopWhenIdle()
                return outcome
            }
            try? await Task.sleep(for: .milliseconds(15))
        }
    }

    /// Starting the stream counts toward `limit`.
    func waitForChange(display id: UInt32, focus: Set<Int>?, limit: Duration) async throws -> AdaptiveWaiter.Outcome {
        let start = Date()
        let deadline = ContinuousClock.now + limit
        do {
            try await watchRetrying(id)
        } catch {
            try Task.checkCancellation()
            lock.withLock { lastError = "\(error)" }
            StardiveLog.shared.write("mcp", "settle stream unavailable, waiting in full: \(error)")
            try await Task.sleep(until: deadline)
            return .unavailable("\(error)")
        }
        lock.withLock {
            waiting = (AdaptiveWaiter(cap: limit / .seconds(1), before: history.actionStarted(at: start), focus: focus), start)
        }
        defer {
            lock.withLock { waiting = nil }
            stopWhenIdle()
        }
        while true {
            let outcome = lock.withLock { () -> AdaptiveWaiter.Outcome in
                guard let waiter = waiting?.waiter else { return .waiting }
                let now = Date()
                let outcome = waiter.outcome(at: now.timeIntervalSince(start))
                history.settled(waiter, outcome, at: now)
                return outcome
            }
            if outcome != .waiting { return outcome }
            try await Task.sleep(for: .milliseconds(15))
        }
    }

    /// Runs `action` and says whether it visibly landed in `focus` (near `target`, for a click) within `window`. With no
    /// change signal (the stream won't start, or delivers no first frame) the action isn't run: `.skipped`. Its frames stay
    /// out of the history, so a late effect of the input is never taken for animation by the settle after it.
    func probe(display id: UInt32, focus: Set<Int>?, target: Int?, within window: Duration,
               _ action: () async throws -> Void) async throws -> BackgroundOutcome {
        do {
            try await watchRetrying(id)
        } catch {
            lock.withLock { lastError = "\(error)" }
            return .skipped
        }
        guard await primed() else { return .skipped }
        let start = Date()
        lock.withLock {
            probing = BackgroundProbe(before: history.recent(at: start), focus: focus, target: target)
            started = start
        }
        defer {
            lock.withLock { probing = nil }
            stopWhenIdle()
        }
        try await action()
        return try await BackgroundProbe.wait(upTo: window) { lock.withLock { probing?.landed == true } }
    }

    /// A stream can fail to start once (a display reconfiguring, capture being re-approved); try again before giving up.
    private func watchRetrying(_ wanted: UInt32) async throws {
        try await switching.run { [self] in
            do {
                try await watch(wanted)
            } catch {
                StardiveLog.shared.write("mcp", "settle stream didn't start, retrying: \(error)")
                await stop()
                try await Task.sleep(for: .milliseconds(300))
                try await watch(wanted)
            }
            // Counts as a use: the idle timer mustn't stop the stream under this action, and must once an action fails.
            stopWhenIdle()
        }
    }

    /// Only within `switching`, like `stop`.
    private func watch(_ wanted: UInt32) async throws {
        if lock.withLock({ display == wanted && capture != nil }) { return }
        await stop()
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let matching: [SCDisplay] = content.displays.filter { (candidate: SCDisplay) -> Bool in candidate.displayID == wanted }
        guard let target = matching.first else { throw DesktopError("no display \(wanted)") }
        let stardive = await stardiveApp(in: content)
        let config = SCStreamConfiguration()
        config.width = DirtyCells.columns * DirtyCells.pixels
        config.height = DirtyCells.rows * DirtyCells.pixels
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.queueDepth = 3
        config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        config.showsCursor = false
        let stream = SCStream(filter: SCContentFilter(display: target, excludingApplications: stardive.map { [$0] } ?? [], exceptingWindows: []),
                              configuration: config, delegate: nil)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        lock.withLock {
            capture = stream
            display = wanted
            (last, primedAt) = (nil, nil)
            history.clear()
        }
        do {
            try await stream.startCapture()
        } catch {
            lock.withLock {
                capture = nil
                display = nil
            }
            throw error
        }
    }

    /// The Stardive app, left out of the stream so its pointer's stardust isn't taken for an action's effect. An action
    /// starts watching before the pointer shows, and with no window on screen Stardive isn't in `content`: only then is it
    /// looked up among all windows, which is slow (about 0.5 s, against 20 ms).
    private func stardiveApp(in content: SCShareableContent) async -> SCRunningApplication? {
        guard let stardivePID else { return nil }
        if let known = lock.withLock({ stardive }) { return known }
        var found = content.applications.first { $0.processID == stardivePID }
        if found == nil {
            let all = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            found = all?.applications.first { $0.processID == stardivePID }
        }
        lock.withLock { stardive = found }
        return found
    }

    private func stopWhenIdle() {
        let ticket = lock.withLock { () -> Int in
            uses += 1
            return uses
        }
        Task { [weak self] in
            try? await Task.sleep(for: Self.idle)
            guard let self else { return }
            try? await switching.run { [self] in
                guard lock.withLock({ uses == ticket }) else { return }
                await stop()
            }
        }
    }

    private func stop() async {
        let old = lock.withLock { () -> SCStream? in
            defer { capture = nil; display = nil }
            return capture
        }
        try? await old?.stopCapture()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete
        else { return }
        guard let image = buffer.imageBuffer else { return }
        CVPixelBufferLockBaseAddress(image, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(image)
        let frame = UnsafeRawBufferPointer(start: CVPixelBufferGetBaseAddress(image), count: bytesPerRow * CVPixelBufferGetHeight(image))
        let now = Date()
        lock.withLock {
            // A late frame of a stream already replaced: another display's picture.
            guard stream === capture else { return }
            defer { last = Array(frame) }
            guard let last else {
                primedAt = now
                return
            }
            let cells = last.withUnsafeBytes { DirtyCells.changed(from: $0, to: frame, bytesPerRow: bytesPerRow) }
            let t = now.timeIntervalSince(started)
            if let since = waiting?.since { waiting?.waiter.frame(cells, at: now.timeIntervalSince(since)) }
            if probing != nil {
                probing?.frame(cells)
                return
            }
            if settler != nil {
                settler?.frame(cells, at: t)
            } else if waiting == nil {
                history.record(cells, at: now)
            }
        }
    }
}
