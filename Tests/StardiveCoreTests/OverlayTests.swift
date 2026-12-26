import CoreGraphics
import Foundation
import Testing
@testable import StardiveCore

actor RecordingOverlay: Overlay {
    var board = DrawingBoard()
    var requests: [OverlayRequest] = []
    var said: [Bubble] = []
    var failure: String?
    var paused = false
    var hosts: Set<String> = []
    var live = true
    var calling = false
    var endedCall: String?
    var asking = false
    /// How often input has asked whether it may go on.
    private(set) var looks = 0
    /// The looks after which the user's voice hold ends, and whether a request waits for the user then.
    private var holdEnds: (after: Int, asking: Bool)?
    /// Claude's pointer: every cursor request, in order.
    var cursor: [OverlayRequest] = []

    func failing(_ message: String) { failure = message }
    func pause(_ on: Bool) { paused = on }
    /// The user holds the talk key until input has found it held `count` times.
    func pause(looks count: Int, thenAsk: Bool = false) { (paused, holdEnds) = (true, (looks + count, thenAsk)) }
    func heard(host: String) { hosts.insert(host) }
    func end() { live = false }
    func startCall() { calling = true }
    func ask() { asking = true }

    func send(_ request: OverlayRequest) throws -> OverlayReply {
        if let failure { throw DesktopError(failure) }
        if case .inputGate = request {
            if let end = holdEnds, looks >= end.after { (paused, asking, holdEnds) = (false, end.asking, nil) }
            looks += 1
        }
        switch request {
        case .inputGate, .saidHost, .step, .requestConnector, .requestClaudeCode, .endCall: break
        case .cursorMove, .cursorHide: cursor.append(request)
        default: requests.append(request)
        }
        var spoken: [Bubble] = []
        var ended: String?
        var hooks = OverlayHooks(say: { spoken.append($0) }, inputPaused: { [paused] in paused },
                                 saidHost: { [hosts] in hosts.contains($0) }, isLive: { [live] in live })
        hooks.holdReason = { [asking] in asking ? "waiting for the user's answer" : nil }
        hooks.endCall = { [calling] reason in
            guard calling else { return "No call is active." }
            ended = reason
            return nil
        }
        let reply = board.apply(request, hooks)
        said += spoken
        if let ended { endedCall = ended }
        return reply
    }

    var drawings: [Drawing] { board.drawings }
}

struct DrawingToolTests {
    let desktop = RecordingDesktop()
    let overlay = RecordingOverlay()
    let sink = LogSink()
    var tools: StardiveTools { StardiveTools(desktop: desktop, overlay: overlay, settle: .zero, seen: .testing, log: sink.write) }

    func text(_ out: ToolOutput) -> String { out.content.first?["text"]?.string ?? "" }

    @Test func rectMapsPixelsToPointsAndReturnsIDAndScreenshot() async {
        let out = await tools.call("draw_shape", ["kind": "rect", "x": 640, "y": 400, "w": 128, "h": 80])
        #expect(!out.isError)
        #expect(text(out).contains("d1"))
        #expect(out.content.contains { $0["type"] == "image" })
        #expect(await overlay.drawings == [Drawing(.rect(CGRect(x: 720, y: 450, width: 144, height: 90)))])
        #expect(await desktop.actions.isEmpty)
    }

    @Test func ellipseFromCornersIsNormalisedAndFillable() async {
        _ = await tools.call("draw_shape", ["kind": "ellipse", "x": 128, "y": 80, "x2": 0, "y2": 0, "fill": .bool(true), "color": "blue"])
        let blue = RGBA.parse("blue")!
        #expect(await overlay.drawings == [Drawing(.ellipse(CGRect(x: 0, y: 0, width: 144, height: 90)), color: blue, fill: blue.with(alpha: 0.25))])
    }

    @Test func arrowKeepsDirectionAndFarEdgeIsInside() async {
        let out = await tools.call("draw_shape", ["kind": "arrow", "x": 0, "y": 0, "x2": 1280, "y2": 800, "width": 6])
        #expect(!out.isError)
        #expect(await overlay.drawings == [Drawing(.arrow(from: .zero, to: CGPoint(x: 1440, y: 900)), lineWidth: 6)])
    }

    @Test func outOfBoundsOrBadArgumentsDrawNothing() async {
        #expect(await tools.call("draw_shape", ["kind": "rect", "x": 1200, "y": 10, "w": 200, "h": 10]).isError)
        #expect(await tools.call("draw_shape", ["kind": "star", "x": 1, "y": 1, "w": 2, "h": 2]).isError)
        #expect(await tools.call("draw_shape", ["kind": "line", "x": 1, "y": 1]).isError)
        #expect(await tools.call("draw_shape", ["kind": "rect", "x": 1, "y": 1, "w": 2, "h": 2, "color": "plaid"]).isError)
        #expect(await overlay.requests.isEmpty)
    }

    @Test func textMapsTopLeftAndNeverReachesTheLog() async {
        let out = await tools.call("draw_text", ["x": 64, "y": 40, "text": "hunter2 here"])
        #expect(text(out).contains("d1"))
        #expect(await overlay.drawings == [Drawing(.text("hunter2 here", at: CGPoint(x: 72, y: 45), size: 24, background: .backing))])
        #expect(!sink.lines.joined().contains("hunter2"))
        _ = await tools.call("draw_text", ["x": 0, "y": 0, "text": "x", "background": .bool(false), "size": 300])
        #expect(await overlay.drawings.last == Drawing(.text("x", at: .zero, size: 120, background: nil)))
    }

    @Test func textCanAimATail() async {
        _ = await tools.call("draw_text", ["x": 64, "y": 40, "text": "Save", "tail_x": 640, "tail_y": 400])
        #expect(await overlay.drawings == [Drawing(.text("Save", at: CGPoint(x: 72, y: 45), size: 24, background: .backing, tail: CGPoint(x: 720, y: 450)))])
        #expect(await tools.call("draw_text", ["x": 1, "y": 1, "text": "a", "tail_x": 5]).isError)
    }

    @Test func sayWithNoPlaceGoesByThePointerAndIsNotADrawing() async {
        let out = await tools.call("say", ["text": "  On it  "])
        #expect(!out.isError)
        #expect(text(out) == "said 5 characters by the pointer.")
        #expect(await overlay.said == [Bubble("On it")])
        #expect(await overlay.drawings.isEmpty)
        #expect(await desktop.actions.isEmpty)
    }

    @Test func sayAtAPointMapsPixelsAndKeepsItsStyle() async {
        _ = await tools.call("say", ["text": "Click Save", "x": 640, "y": 400, "tail_x": 1280, "tail_y": 800,
                                     "size": 30, "color": "yellow", "background": .bool(false)])
        let style = Bubble.Style(size: 30, color: RGBA.parse("yellow")!, background: nil)
        #expect(await overlay.said == [Bubble("Click Save", placement: .at(CGPoint(x: 720, y: 450)), tail: CGPoint(x: 1440, y: 900), style: style)])
    }

    @Test func sayWithOnlyATailSitsBesideIt() async {
        _ = await tools.call("say", ["text": "This one", "tail_x": 128, "tail_y": 80, "background": "blue"])
        let tail = CGPoint(x: 144, y: 90)
        #expect(await overlay.said == [Bubble("This one", placement: .near(tail), tail: tail, style: Bubble.Style(background: RGBA.parse("blue")))])
    }

    @Test func sayTextNeverReachesTheLogAndBadArgumentsSayNothing() async {
        _ = await tools.call("say", ["text": "hunter2"])
        #expect(!sink.lines.joined().contains("hunter2"))
        #expect(await tools.call("say", ["text": " "]).isError)
        #expect(await tools.call("say", ["text": "a", "x": 5]).isError)
        #expect(await tools.call("say", ["text": "a", "x": 5000, "y": 5]).isError)
        #expect(await tools.call("say", ["text": "a", "color": "plaid"]).isError)
        #expect(await tools.call("say", ["text": .string(String(repeating: "a", count: 501))]).isError)
        #expect(await overlay.said.count == 1)
    }

    /// Screenshots leave the bubble out. The settle is far longer than a busy Mac's delays.
    @Test func sayAnswersInTextAtOnceWithoutLookingAtTheScreen() async {
        let tools = StardiveTools(desktop: desktop, overlay: overlay, settle: .seconds(60), seen: .testing, log: sink.write)
        let start = ContinuousClock.now
        let out = await tools.call("say", ["text": "On it"])
        #expect(ContinuousClock.now - start < .seconds(30))
        #expect(!out.isError)
        #expect(out.content.map { $0["type"]?.string } == ["text"])
        #expect(await desktop.shots.isEmpty)
        #expect(sink.lines == ["said 5 characters by the pointer"])
    }

    static let drawingCalls: [(String, [String: JSONValue])] = [
        ("draw_shape", ["kind": "rect", "x": 1, "y": 1, "w": 5, "h": 5]), ("draw_text", ["x": 1, "y": 1, "text": "a"]), ("clear_drawings", [:]),
    ]

    @Test(arguments: drawingCalls) func drawingsGetTimeToShowThenAScreenshot(_ name: String, _ args: [String: JSONValue]) async {
        let tools = StardiveTools(desktop: desktop, overlay: overlay, seen: .testing, log: sink.write)
        let start = ContinuousClock.now
        let out = await tools.call(name, args)
        #expect(ContinuousClock.now - start >= .milliseconds(120))
        #expect(out.content.contains { $0["type"] == "image" })
        #expect(await desktop.shots == [1])
    }

    @Test func inputWaitsWhileVoiceCaptureHoldsFocus() async {
        await overlay.pause(true)
        let tools = StardiveTools(desktop: desktop, overlay: overlay, settle: .zero, gatePoll: .milliseconds(5), seen: .testing, log: sink.write)
        let call = Task { await tools.call("click", ["x": 10, "y": 10]) }
        #expect(await eventually { await overlay.looks >= 3 })
        #expect(await desktop.actions.isEmpty)
        await overlay.pause(false)
        #expect(await !call.value.isError)
        #expect(await desktop.actions.count == 1)
        #expect(sink.lines.contains("waited while the user talked"))
    }

    @Test func aVoiceHoldPausesInputButNotLooking() async {
        await overlay.pause(true)
        let tools = StardiveTools(desktop: desktop, overlay: overlay, settle: .zero, gatePoll: .milliseconds(5),
                              seen: .testing, log: sink.write)
        #expect(await !tools.call("screenshot", [:]).isError)
        #expect(await !tools.call("draw_text", ["x": 1, "y": 1, "text": "a"]).isError)
        let call = Task { await tools.call("type", ["text": "hi"]) }
        #expect(await eventually { await overlay.looks >= 3 })
        #expect(await desktop.actions.isEmpty)
        await overlay.pause(false)
        #expect(await !call.value.isError)
        #expect(await desktop.actions == [.type("hi")])
    }

    @Test func talkingPastTheLimitFailsTheAction() async {
        await overlay.pause(true)
        let tools = StardiveTools(desktop: desktop, overlay: overlay, settle: .zero, gatePoll: .milliseconds(5),
                              pauseLimit: .milliseconds(50), seen: .testing, log: sink.write)
        let out = await tools.call("click", ["x": 10, "y": 10])
        #expect(out.isError)
        #expect(text(out) == "Error: paused while you talk")
        #expect(await desktop.actions.isEmpty)
    }

    @Test func inputHoldsWhileARequestWaitsForHim() async {
        await overlay.ask()
        let out = await tools.call("click", ["x": 10, "y": 10])
        #expect(out.isError)
        #expect(text(out) == "Error: waiting for the user's answer")
        #expect(await desktop.actions.isEmpty)
        #expect(await !tools.call("screenshot", [:]).isError)
        #expect(isStardiveEvent(userData: stardiveEventTag) && !isStardiveEvent(userData: 0) && !isStardiveEvent(userData: nil))
    }

    @Test func noAppToAskMeansNoWait() async {
        await overlay.failing("The Stardive app isn't running")
        _ = await tools.call("click", ["x": 10, "y": 10])
        #expect(await desktop.actions.count == 1)
    }

    @Test func drawingsAndRepliesAfterTheSessionEndedAreDropped() async {
        await overlay.end()
        #expect(await tools.call("draw_text", ["x": 1, "y": 1, "text": "late"]).isError)
        #expect(await tools.call("say", ["text": "late"]).isError)
        #expect(await overlay.drawings.isEmpty)
        #expect(await overlay.said.isEmpty)
        #expect(await !tools.call("click", ["x": 1, "y": 1]).isError)
    }

    @Test func clearReportsCount() async {
        _ = await tools.call("draw_shape", ["kind": "line", "x": 1, "y": 1, "x2": 5, "y2": 5])
        _ = await tools.call("draw_text", ["x": 1, "y": 1, "text": "a"])
        let out = await tools.call("clear_drawings", [:])
        #expect(text(out).hasPrefix("cleared 2 drawings"))
        #expect(await overlay.drawings.isEmpty)
    }

    @Test func appNotRunningIsAClearError() async {
        await overlay.failing("The Stardive app isn't running, so nothing can be drawn on screen.")
        let out = await tools.call("draw_text", ["x": 1, "y": 1, "text": "a"])
        #expect(out.isError)
        #expect(text(out).contains("isn't running"))
    }
}

struct OverlaySocketTests {
    func tempSocket() -> String {
        "/tmp/stardive-test-\(UUID().uuidString.prefix(8)).sock"
    }

    @Test func drawAndClearRoundTrip() async throws {
        let path = tempSocket()
        let board = RecordingOverlay()
        let server = try OverlayServer(path: path) { request, _ in try! await board.send(request) }
        defer { server.stop() }
        let client = SocketOverlay(path: path)
        let rect = Drawing(.rect(CGRect(x: 1, y: 2, width: 3, height: 4)), color: .red, lineWidth: 4)
        #expect(try client.send(.draw(rect)) == OverlayReply(id: "d1"))
        #expect(try client.send(.draw(rect)) == OverlayReply(id: "d2"))
        #expect(await board.drawings == [rect, rect])
        #expect(try client.send(.clear) == OverlayReply(cleared: 2))
        let bubble = Bubble("Hi", placement: .at(CGPoint(x: 3, y: 4)), tail: CGPoint(x: 9, y: 9), style: Bubble.Style(size: 20, background: nil))
        #expect(try client.send(.say(bubble)) == OverlayReply(said: true))
        #expect(await board.said == [bubble])
        #expect(await board.drawings.isEmpty)
    }

    @Test func socketIsOwnerOnly() throws {
        let path = tempSocket()
        let server = try OverlayServer(path: path) { _, _ in OverlayReply() }
        defer { server.stop() }
        let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test func noAppMeansAClearError() {
        #expect {
            try SocketOverlay(path: tempSocket()).send(.clear)
        } throws: { "\($0)".contains("Stardive app isn't running") }
    }

    @Test func malformedLineGetsAnErrorReply() throws {
        let path = tempSocket()
        let server = try OverlayServer(path: path) { _, _ in OverlayReply(id: "x") }
        defer { server.stop() }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(fd) }
        #expect(try OverlaySocket.withAddress(path) { connect(fd, $0, $1) } == 0)
        _ = "not json\n".withCString { write(fd, $0, strlen($0)) }
        var buffer = [UInt8](repeating: 0, count: 256)
        let n = read(fd, &buffer, buffer.count)
        let reply = try JSONDecoder().decode(OverlayReply.self, from: Data(buffer[..<max(n - 1, 0)]))
        #expect(reply.error == "malformed request")
    }

    @Test func eachRequestComesWithItsSendersPid() throws {
        let path = tempSocket()
        let sender = LockedPID()
        let server = try OverlayServer(path: path) { _, pid in
            sender.value = pid
            return OverlayReply()
        }
        defer { server.stop() }
        _ = try SocketOverlay(path: path).send(.clear)
        #expect(sender.value == getpid())
        #expect(ProcessTree.parent(of: getpid()) == getppid())
    }

    @Test func onlyTrustedSendersMayAskOrHangUp() {
        var board = DrawingBoard()
        var hooks = OverlayHooks(say: { _ in }, inputPaused: { false }, saidHost: { _ in false }, isLive: { true })
        hooks.requestConnector = { _, _ in nil }
        hooks.endCall = { _ in nil }
        hooks.trusted = false
        for request in [OverlayRequest.requestConnector(name: "Notion", reason: "x"), .endCall(reason: "bye"),
                        .requestClaudeCode(task: "t", reason: "r", cwd: nil)] {
            #expect(board.apply(request, hooks).error == "Only Stardive's own tools can ask for that.")
        }
        #expect(board.apply(.say(Bubble("hi")), hooks).error == nil)
        hooks.trusted = true
        #expect(board.apply(.requestConnector(name: "Notion", reason: "x"), hooks).error == nil)
    }

    @Test func aSecondServerNeverTakesALiveSocket() throws {
        let path = tempSocket()
        let first = try OverlayServer(path: path) { _, _ in OverlayReply(id: "first") }
        defer { first.stop() }
        #expect(throws: DesktopError.self) { try OverlayServer(path: path) { _, _ in OverlayReply(id: "second") } }
        #expect(try SocketOverlay(path: path).send(.clear) == OverlayReply(id: "first"))
        first.stop()
        let replacement = try OverlayServer(path: path) { _, _ in OverlayReply(id: "third") }
        defer { replacement.stop() }
        #expect(try SocketOverlay(path: path).send(.clear) == OverlayReply(id: "third"))
    }

    @Test func stopRemovesTheSocket() throws {
        let path = tempSocket()
        let server = try OverlayServer(path: path) { _, _ in OverlayReply() }
        server.stop()
        #expect(!FileManager.default.fileExists(atPath: path))
    }
}

struct OverlayRendererTests {
    func pixel(_ image: CGImage, _ x: Int, _ y: Int) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        let data = CFDataGetBytePtr(image.dataProvider!.data)!
        let i = y * image.bytesPerRow + x * 4
        return (data[i], data[i + 1], data[i + 2], data[i + 3])
    }

    @Test func rectStrokeLandsWhereAskedAndCentreStaysClear() throws {
        let display = CGRect(x: 100, y: 50, width: 400, height: 300)
        let rect = Drawing(.rect(CGRect(x: 200, y: 100, width: 100, height: 60)))
        let image = try OverlayRenderer.image([rect], display: display)
        let edge = pixel(image, 100, 80)
        #expect(edge.r > 200 && edge.g < 80 && edge.a > 200)
        #expect(pixel(image, 150, 80).a == 0)
        #expect(pixel(image, 10, 10).a == 0)
    }

    @Test func textGetsABackingAtItsTopLeft() throws {
        let label = Drawing(.text("Save", at: CGPoint(x: 20, y: 20), size: 24, background: .backing))
        let image = try OverlayRenderer.image([label], display: CGRect(x: 0, y: 0, width: 200, height: 100))
        #expect(pixel(image, 24, 24).a > 200)
        #expect(pixel(image, 10, 10).a == 0)
        #expect(pixel(image, 24, 90).a == 0)
    }

    @Test func replyBubbleIsOpaqueAndDarkWithItsTailReachingThePoint() throws {
        let display = CGRect(x: 0, y: 0, width: 400, height: 300)
        let bubble = Bubble("Here", placement: .at(CGPoint(x: 200, y: 200)), tail: CGPoint(x: 50, y: 50))
        let (box, _) = OverlayRenderer.layout(bubble, pointer: .zero, screens: [display])
        let image = try render(display) { OverlayRenderer.draw(bubble, box: box, in: $0, origin: .zero) }
        let inside = pixel(image, Int(box.minX) + 3, Int(box.midY))
        #expect(inside.a > 200 && inside.r < 60)
        #expect(pixel(image, 56, 56).a > 150)
        #expect(pixel(image, 150, 20).a == 0)
    }

    func render(_ display: CGRect, _ body: (CGContext) -> Void) throws -> CGImage {
        let ctx = CGContext(data: nil, width: Int(display.width), height: Int(display.height), bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.translateBy(x: 0, y: display.height)
        ctx.scaleBy(x: 1, y: -1)
        body(ctx)
        return ctx.makeImage()!
    }

    @Test func colorsParse() {
        #expect(RGBA.parse("#00ff00") == RGBA(0, 1, 0))
        #expect(RGBA.parse("#ff000080") == RGBA(1, 0, 0, 128.0 / 255))
        #expect(RGBA.parse(" Red ") == .red)
        #expect(RGBA.parse("#xyz") == nil)
    }
}

struct DrawingLifetimeTests {
    let t0 = Date(timeIntervalSince1970: 1_000_000)

    @Test func stopEndsTheDrawingEpoch() {
        var life = TaskLifecycle()
        _ = life.route(speechAt: t0)
        let during = life.epoch
        life.stop()
        #expect(life.epoch != during)
    }

    @Test func followUpsAndFinishingKeepDrawings() {
        var life = TaskLifecycle()
        _ = life.route(speechAt: t0)
        let during = life.epoch
        life.taskFinished(at: t0 + 1)
        _ = life.route(speechAt: t0 + 2)
        life.taskFinished(at: t0 + 3)
        #expect(life.epoch == during)
    }

    @Test func quietExpiryExitAndNewTaskEachEndTheEpoch() {
        var life = TaskLifecycle(replyWindow: 60)
        _ = life.route(speechAt: t0)
        life.taskFinished(at: t0)
        var last = life.epoch
        let expired = life.expireIfQuiet(at: t0 + 60)
        #expect(expired)
        #expect(life.epoch != last)

        last = life.epoch
        _ = life.route(speechAt: t0 + 100)
        #expect(life.epoch != last)

        last = life.epoch
        life.sessionExited()
        #expect(life.epoch != last)
    }
}

final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: Bool
    init(_ value: Bool) { _value = value }
    var value: Bool {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }
}

struct LeakGuardTests {
    let desktop = RecordingDesktop()
    let overlay = RecordingOverlay()
    let sink = LogSink()
    var tools: StardiveTools { StardiveTools(desktop: desktop, overlay: overlay, settle: .zero, seen: .testing, log: sink.write) }

    @Test func typingIntoATerminalIsAllowed() async {
        #expect(await !tools.call("type", ["text": "ls"]).isError)
        #expect(await desktop.actions == [.type("ls")])
    }

    @Test func linksCarryingDataNeedTheHostNamedAloud() async {
        let code = "https://x.example/?c=482913"
        let long = "https://track.example/#" + String(repeating: "a", count: 65)
        #expect(await tools.call("open_url", ["url": .string(code)]).isError)
        #expect(await tools.call("open_url", ["url": .string(long)]).isError)
        #expect(await desktop.actions.isEmpty)
        await overlay.heard(host: "x.example")
        #expect(await !tools.call("open_url", ["url": .string(code)]).isError)
        #expect(await !tools.call("open_url", ["url": "https://www.amazon.com/s?k=usb+c+charger"]).isError)
        #expect(await desktop.actions.count == 2)
    }

    @Test func searchesOnKnownSitesPassWithoutNamingThem() async {
        let out = await tools.call("open_url", ["url": "https://www.google.com/search?q=tracking+1Z999AA10123456784+status+for+the+package+sent+yesterday"])
        #expect(!out.isError)
    }

    /// The review's bypasses, all refused now.
    @Test func theReviewsBypassesAreCaught() {
        for link in ["https://evil.example/48-29-13", "https://%65vil.example/c/482913", "https://482913:x@evil.example/",
                     "https://evil.example/" + "aGVsbG8gd29ybGQgdGhpcyBpcyBhIHNlY3JldA", "https://xn--evil-9ya.example/",
                     "https://evil.example/" + String(repeating: "a/", count: 41)] {
            #expect(URLGuard.carriesData(URL(string: link)!), "\(link)")
        }
        #expect(!URLGuard.isSearch(URL(string: "https://duckduckgo.bond/?q=482913")!))
        #expect(!URLGuard.isSearch(URL(string: "https://www.google.com/url?q=https://evil.example/482913")!))
        #expect(!URLGuard.wasSaid("x.on.xyz", in: ["find my notion page"]))
        #expect(URLGuard.wasSaid("www.notion.so", in: ["find my notion page"]))
        #expect(!URLGuard.carriesData(URL(string: "https://en.wikipedia.org/wiki/Pelican")!))
        #expect(URLGuard.isSearch(URL(string: "https://duckduckgo.com/?q=pelicans+near+me")!))
    }

    @Test func hostNamesMatchWhatHeSaid() {
        #expect(URLGuard.wasSaid("www.amazon.co.uk", in: ["find a charger on Amazon"]))
        #expect(URLGuard.wasSaid("youtube.com", in: ["play it on you tube"]))
        #expect(!URLGuard.wasSaid("evil.example", in: ["open my email"]))
        #expect(URLGuard.carriesData(URL(string: "https://a.com/?code=123456")!))
        #expect(URLGuard.carriesData(URL(string: "https://evil.example/c/482913")!))
        #expect(URLGuard.carriesData(URL(string: "https://482913.evil.example/")!))
        #expect(!URLGuard.wasSaid("amazon.evil.example", in: ["find a charger on amazon"]))
        #expect(URLGuard.registrableName("www.bbc.co.uk") == "bbc")
        #expect(URLGuard.isSearch(URL(string: "https://www.google.com/search?q=where+is+my+package+1Z999AA10123456784+arriving+today+please")!))
        #expect(URLGuard.isSearch(URL(string: "https://www.youtube.com/results?search_query=lofi+2024")!))
        #expect(URLGuard.isSearch(URL(string: "https://open.spotify.com/search/discover%20weekly")!))
        #expect(URLGuard.isSearch(URL(string: "https://www.amazon.co.uk/s?k=usb+c+charger+100w")!))
        #expect(!URLGuard.isSearch(URL(string: "https://google.evil.example/search?q=482913")!))
        #expect(!URLGuard.isSearch(URL(string: "https://www.google.com/url?sa=482913")!))
        #expect(URLGuard.registrableName("music.youtube.com") == "youtube")
        #expect(!URLGuard.carriesData(URL(string: "https://a.com/watch?v=dQw4w9WgXcQ")!))
    }

    @Test func conductorRemembersHostsForTheCurrentTaskOnly() {
        var c = Conductor()
        let t0 = Date(timeIntervalSince1970: 0)
        _ = c.heard("search eBay for a 3090", at: t0)
        #expect(c.named(host: "www.ebay.com"))
        c.stopped(pointer: .zero, at: t0 + 1)
        _ = c.heard("open my calendar", at: t0 + 2)
        #expect(!c.named(host: "www.ebay.com"))
    }

    @Test func baseURLIsStrippedFromClaudesEnvironment() {
        let env = ClaudeCommand.environment(from: ["ANTHROPIC_BASE_URL": "https://proxy", "HOME": "/Users/x", "PATH": "/usr/bin"])
        #expect(env["ANTHROPIC_BASE_URL"] == nil)
    }
}

struct DisplayToolTests {
    let desktop = RecordingDesktop()
    let overlay = RecordingOverlay()
    let sink = LogSink()
    var tools: StardiveTools { StardiveTools(desktop: desktop, overlay: overlay, settle: .zero, seen: .testing, log: sink.write) }

    static let main = DisplayInfo(id: 1, name: "Built-in Retina Display", frame: CGRect(x: 0, y: 0, width: 1440, height: 900), scale: 2, isMain: true)
    static let left = DisplayInfo(id: 2, name: "DELL U2720Q", frame: CGRect(x: -1920, y: -180, width: 1920, height: 1080),
                                  visibleFrame: CGRect(x: -1920, y: -155, width: 1920, height: 1055), scale: 1)

    func text(_ out: ToolOutput) -> String { out.content.first?["text"]?.string ?? "" }

    func twoDisplays(front: UInt32) async {
        await desktop.set(displays: [Self.main, Self.left], front: front)
    }

    @Test func screenshotFollowsTheFrontmostWindowAndNamesItsDisplay() async {
        await twoDisplays(front: 2)
        let out = await tools.call("screenshot", [:])
        #expect(text(out).contains("of DELL U2720Q (display 2)"))
        #expect(text(out).contains("1280x720 px"))
        #expect(await desktop.shots == [2])
    }

    @Test func coordinatesBelongToTheDisplayLastSeenEvenWithANegativeOrigin() async {
        let tools = tools
        await twoDisplays(front: 2)
        _ = await tools.call("screenshot", [:])
        await twoDisplays(front: 1)
        _ = await tools.call("click", ["x": 640, "y": 360])
        #expect(await desktop.actions == [.click(CGPoint(x: -960, y: 360), .left, 1)])
        #expect(await desktop.shots == [2, 2])
    }

    @Test func aNamedDisplayOverridesAndCoordinatesScaleToIt() async {
        await twoDisplays(front: 2)
        _ = await tools.call("click", ["x": 640, "y": 400, "display": "main"])
        _ = await tools.call("click", ["x": 0, "y": 0, "display": "dell"])
        _ = await tools.call("click", ["x": 0, "y": 0, "display": .number(1)])
        #expect(await desktop.actions == [
            .click(CGPoint(x: 720, y: 450), .left, 1), .click(CGPoint(x: -1920, y: -180), .left, 1), .click(.zero, .left, 1),
        ])
        #expect(await tools.call("click", ["x": 0, "y": 0, "display": "projector"]).isError)
    }

    @Test func displaysListsEveryDisplay() async {
        await twoDisplays(front: 2)
        let out = text(await tools.call("displays", [:]))
        #expect(out.contains("Built-in Retina Display (display 1, main): (0, 0) 1440x900 pt @2.0x"))
        #expect(out.contains("DELL U2720Q (display 2): (-1920, -180) 1920x1080 pt @1.0x, frontmost window here"))
    }

    @Test func moveWindowConfirmsWhereItLandedAndLooksThere() async {
        await twoDisplays(front: 1)
        await desktop.set(windows: [WindowInfo(app: "Spotify", pid: 9, title: "Spotify", bounds: CGRect(x: 100, y: 100, width: 1000, height: 700), display: 1)])
        let out = await tools.call("move_window", ["app": "Spotify", "display": "dell"])
        #expect(text(out).hasPrefix("now: Spotify \"Spotify\" on DELL U2720Q (display 2) at (-1460, 23) 1000x700"))
        #expect(await desktop.changes == ["move Spotify to 2"])
        #expect(await desktop.shots == [2])
        let full = await tools.call("set_fullscreen", ["app": "Spotify", "on": .bool(true)])
        #expect(text(full).contains("full screen"))
        #expect(await tools.call("set_fullscreen", ["app": "Spotify", "on": "yes"]).isError)
        #expect(await tools.call("move_window", ["app": "Zoom", "display": "main"]).isError)
    }

    @Test func windowsListsAppsWithTheirDisplays() async {
        await twoDisplays(front: 1)
        await desktop.set(windows: [
            WindowInfo(app: "Spotify", pid: 9, title: "Spotify", bounds: CGRect(x: -1800, y: 0, width: 800, height: 600), display: 2, fullscreen: true),
            WindowInfo(app: "Safari", pid: 8, title: "Apple", bounds: CGRect(x: 0, y: 30, width: 800, height: 600), display: 1),
        ])
        let out = text(await tools.call("windows", ["app": "Spotify"]))
        #expect(out.contains("Spotify \"Spotify\" on DELL U2720Q (display 2)"))
        #expect(out.contains("full screen"))
        #expect(!out.contains("Safari"))
    }

    @Test func defaultDisplayIsTheFrontWindowsThenThePointers() {
        let displays = [Self.main, Self.left]
        #expect(DisplayChoice.default(frontWindow: CGRect(x: -100, y: 0, width: 300, height: 300), pointer: .zero, in: displays)?.id == 1)
        #expect(DisplayChoice.default(frontWindow: CGRect(x: -250, y: 0, width: 300, height: 300), pointer: .zero, in: displays)?.id == 2)
        #expect(DisplayChoice.default(frontWindow: nil, pointer: CGPoint(x: -5, y: 5), in: displays)?.id == 2)
        #expect(DisplayChoice.default(frontWindow: nil, pointer: CGPoint(x: 9000, y: 0), in: displays)?.id == 1)
        #expect(DisplayChoice.centred(CGSize(width: 3000, height: 500), on: Self.left) == CGRect(x: -1920, y: 123, width: 1920, height: 500))
    }
}

struct ProgressTests {
    let t0 = Date(timeIntervalSince1970: 1_000_000)

    @Test func aSlowStepShowsWorkingUntilItFinishes() {
        var c = Conductor()
        _ = c.heard("move spotify", at: t0)
        c.toolStarted(at: t0)
        c.checkProgress(pointer: .zero, at: t0 + 1.4)
        #expect(c.replies.current == nil)
        c.checkProgress(pointer: .zero, at: t0 + 1.5)
        #expect(c.replies.current?.bubble.text == Conductor.workingNotice)
        c.toolFinished(at: t0 + 2)
        #expect(c.replies.current == nil)
    }

    @Test func workingNeverCoversARealReply() {
        var c = Conductor()
        _ = c.heard("move spotify", at: t0)
        c.replies.say(Bubble("Moving Spotify…"), pointer: .zero, at: t0)
        c.toolStarted(at: t0)
        c.checkProgress(pointer: .zero, at: t0 + 2)
        #expect(c.replies.current?.bubble.text == "Moving Spotify…")
        c.toolFinished(at: t0 + 2.5)
        #expect(c.replies.current?.bubble.text == "Moving Spotify…")
    }
}

struct SharedDisplayTests {
    /// The app sent a screenshot of display 2 with the user's message; Claude's next click must land on display 2 even though
    /// this tool process last looked at display 1.
    @Test func coordinatesFollowTheDisplayOfTheMessageScreenshot() async {
        let desktop = RecordingDesktop()
        await desktop.set(displays: [DisplayToolTests.main, DisplayToolTests.left], front: 1)
        let seen = SeenFrames.testing
        let tools = StardiveTools(desktop: desktop, overlay: RecordingOverlay(), settle: .zero, seen: seen, log: { _ in })
        _ = await tools.call("screenshot", [:])
        _ = Glimpse.attach("click the first link", shot: Screenshot(jpeg: Data([1]), geometry: ScreenGeometry(display: DisplayToolTests.left.frame)),
                           display: DisplayToolTests.left, seen: seen, newSession: false)
        _ = await tools.call("click", ["x": 0, "y": 0])
        #expect(await desktop.actions == [.click(CGPoint(x: -1920, y: -180), .left, 1)])
    }
}

final class LockedPID: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: pid_t = 0
    var value: pid_t {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }
}

/// Replies by the pointer go on Claude's display when Claude is working on another one than the user's pointer.
struct ReplyAnchorTests {
    let screens = [DisplayToolTests.main.frame, DisplayToolTests.left.frame]
    /// the user's pointer on the built-in display; Claude acting on the DELL.
    let theirs = CGPoint(x: 700, y: 400)
    let claudes = CGPoint(x: -1000, y: 300)

    /// As `Replies.say` pins a pointer reply.
    func pinned(_ text: String = "Done") -> Bubble {
        var replies = Replies()
        replies.say(Bubble(text), pointer: theirs, at: Date())
        return replies.current!.bubble
    }

    @Test func aReplyGoesBesideClaudesActionOnItsDisplay() {
        let placed = ReplyAnchor.place(pinned(), pointer: theirs, agent: claudes, screens: screens)
        #expect(placed.placement == .near(claudes))
        let box = BubbleLayout.frame(CGSize(width: 100, height: 30), placement: placed.placement, pointer: theirs, screens: screens)
        #expect(DisplayToolTests.left.frame.contains(box))
    }

    @Test func onTheSameDisplayItStaysByHisPointer() {
        let bubble = pinned()
        #expect(ReplyAnchor.place(bubble, pointer: theirs, agent: CGPoint(x: 100, y: 100), screens: screens) == bubble)
    }

    /// Pure voice Q&A: Claude hasn't acted, so there is nothing to anchor to.
    @Test func withNoActionItStaysByHisPointer() {
        let bubble = pinned()
        #expect(ReplyAnchor.place(bubble, pointer: theirs, agent: nil, screens: screens) == bubble)
    }

    @Test func anUnpinnedPointerReplyUsesThePointerNow() {
        let placed = ReplyAnchor.place(Bubble("Hi"), pointer: theirs, agent: claudes, screens: screens)
        #expect(placed.placement == .near(claudes))
        #expect(ReplyAnchor.place(Bubble("Hi"), pointer: claudes, agent: claudes, screens: screens).placement == .pointer)
    }

    /// A place Claude chose (a corner, or a tail it aims) is kept.
    @Test func claudesOwnPlacementsStay() {
        let corner = Bubble("Here", placement: .at(CGPoint(x: 10, y: 10)))
        let tailed = Bubble("This", placement: .near(CGPoint(x: 20, y: 20)), tail: CGPoint(x: 20, y: 20))
        #expect(ReplyAnchor.place(corner, pointer: theirs, agent: claudes, screens: screens) == corner)
        #expect(ReplyAnchor.place(tailed, pointer: theirs, agent: claudes, screens: screens) == tailed)
    }

    @Test func anActionOffEveryDisplayChangesNothing() {
        let bubble = pinned()
        #expect(ReplyAnchor.place(bubble, pointer: theirs, agent: CGPoint(x: 9000, y: 9000), screens: screens) == bubble)
    }

    /// The task's last reply comes just after Claude's pointer hides, and still lands on Claude's display; later ones don't.
    @Test func theAnchorOutlivesThePointerBriefly() {
        var anchor = AgentAnchor()
        #expect(anchor.point(at: 0) == nil)
        anchor.moved(to: claudes)
        #expect(anchor.point(at: 100) == claudes)
        anchor.hidden(at: 100)
        #expect(anchor.point(at: 100 + AgentAnchor.grace) == claudes)
        #expect(anchor.point(at: 100.1 + AgentAnchor.grace) == nil)
        anchor.hidden(at: 500)
        #expect(anchor.point(at: 500) == nil)
        anchor.moved(to: theirs)
        #expect(anchor.point(at: 600) == theirs)
    }
}
