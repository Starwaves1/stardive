import AppKit
import StardiveCore

/// Claude's own pointer (`CursorGalaxy`) in a small click-through window: it glides to each point Claude acts on, throws
/// stardust for what it did there, and fades when the task ends. The user's pointer stays the user's. Left out of
/// Claude's screenshots by title, like the reply bubble, and out of the settle stream with the rest of the Stardive app.
@MainActor
final class AgentCursorWindow {
    private let window = OverlayWindow.make(frame: .zero, title: Replies.cursorTitle)
    private let view = AgentCursorView()
    private var ticker: Timer?
    private var pace: Pace?
    private var idle: Timer?
    private var shown = false

    /// Redraws a second: smooth while something flies, slower while the pointer only twinkles.
    private enum Pace: Double {
        case flying = 60, resting = 20
    }

    init() {
        window.contentView = view
        window.alphaValue = 0
    }

    func move(to point: CGPoint, action: CursorAction?) {
        let now = ProcessInfo.processInfo.systemUptime
        let from = shown ? view.galaxy.glide.position(at: now) : nil
        view.galaxy.calm = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        view.galaxy.move(from: from, to: point, action: action, at: now)
        cover([from ?? point, point])
        if !shown {
            shown = true
            window.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { $0.duration = 0.12; window.animator().alphaValue = 1 }
        }
        redraw(at: .flying)
        hide(after: CursorGlide.idleFade)
    }

    /// Hides unless Claude acts again first.
    func hide(after wait: TimeInterval) {
        idle?.invalidate()
        idle = Timer.scheduledTimer(withTimeInterval: wait, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.hide() }
        }
    }

    func hide() {
        idle?.invalidate()
        idle = nil
        guard shown else { return }
        shown = false
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.3; window.animator().alphaValue = 0 }) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.shown else { return }
                self.redraw(at: nil)
                self.window.orderOut(nil)
            }
        }
    }

    private func redraw(at next: Pace?) {
        guard next != pace else { return }
        pace = next
        ticker?.invalidate()
        ticker = next.map { next in
            let timer = Timer(timeInterval: 1 / next.rawValue, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
            RunLoop.main.add(timer, forMode: .common)
            return timer
        }
    }

    /// Once nothing flies any more, the window shrinks from the last glide and its trail to the resting pointer.
    private func tick() {
        if pace == .flying, ProcessInfo.processInfo.systemUptime >= view.galaxy.busyUntil {
            redraw(at: .resting)
            cover([view.galaxy.tip])
        }
        view.needsDisplay = true
    }

    /// Fits the window around `points` and what flies from them, on the display it ends on.
    private func cover(_ points: [CGPoint]) {
        guard let end = points.last else { return }
        var area = CGRect(origin: end, size: .zero)
        for p in points { area = area.union(CGRect(origin: p, size: .zero)) }
        area = area.insetBy(dx: -CursorGalaxy.reach, dy: -CursorGalaxy.reach).integral
        if let display = NSScreen.screens.map(\.displayBounds).first(where: { $0.contains(end) }) { area = area.intersection(display) }
        view.origin = area.origin
        window.setFrame(NSScreen.cocoaRect(area), display: true)
    }
}

final class AgentCursorView: NSView {
    var galaxy = CursorGalaxy()
    /// The view's top left, in global top-left points.
    var origin = CGPoint.zero { didSet { needsDisplay = true } }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        galaxy.draw(ctx, origin: origin, at: ProcessInfo.processInfo.systemUptime)
    }
}

/// `Stardive cursor-tour`: Claude's pointer does one of everything in the middle of the main display, or around a
/// global point given as X,Y. With a folder, it writes the same
/// tour there as 30 fps PNG frames, over dark above and light below, and shows nothing.
enum CursorTourCommand {
    private static let steps: [(x: Double, y: Double, action: CursorAction, wait: TimeInterval)] = [
        (70, 90, .move, 0.7), (250, 80, .click, 1.2), (440, 110, .doubleClick, 1.2), (560, 70, .rightClick, 1.2),
        (330, 95, .scrollDown, 1.0), (330, 95, .scrollRight, 1.0), (90, 70, .dragStart, 0.8), (500, 115, .dragEnd, 1.7),
    ]

    @MainActor
    static func run(_ args: [String]) {
        let spot = args.first?.split(separator: ",").compactMap { Double($0) } ?? []
        if let dir = args.first, spot.count != 2 { return write(to: URL(fileURLWithPath: dir)) }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let cursor = AgentCursorWindow()
        let main = CGDisplayBounds(CGMainDisplayID())
        let center = spot.count == 2 ? CGPoint(x: spot[0], y: spot[1]) : CGPoint(x: main.midX, y: main.midY)
        var delay = 0.2
        for step in steps {
            let point = CGPoint(x: center.x - 320 + step.x, y: center.y - 90 + step.y)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated { cursor.move(to: point, action: step.action) } }
            delay += step.wait
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated { cursor.hide() } }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay + 0.5) {
            print(String(format: "cpu %.2f s over %.1f s", Double(clock()) / Double(CLOCKS_PER_SEC), delay))
            exit(0)
        }
        app.run()
    }

    @MainActor
    private static func write(to dir: URL) {
        let size = CGSize(width: 640, height: 360), scale = 2.0
        var galaxy = CursorGalaxy(), next = 0, due = 1.0, at: CGPoint?
        let end = 1 + steps.map(\.wait).reduce(0, +)
        for frame in 0..<Int((end - 1) * 30) {
            let t = 1 + Double(frame) / 30
            while next < steps.count, t >= due {
                let to = CGPoint(x: steps[next].x, y: steps[next].y)
                galaxy.move(from: at, to: to, action: steps[next].action, at: due)
                (at, due, next) = (to, due + steps[next].wait, next + 1)
            }
            guard let ctx = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            ctx.translateBy(x: 0, y: size.height * scale)
            ctx.scaleBy(x: scale, y: -scale)
            for (top, gray) in [(0.0, 0.09), (180.0, 0.97)] {
                ctx.saveGState()
                ctx.clip(to: CGRect(x: 0, y: top, width: size.width, height: 180))
                ctx.setFillColor(CGColor(gray: gray, alpha: 1))
                ctx.fill(CGRect(origin: .zero, size: size))
                galaxy.draw(ctx, origin: CGPoint(x: 0, y: -top), at: t)
                ctx.restoreGState()
            }
            guard let image = ctx.makeImage(), let png = try? OverlayRenderer.png(image) else { continue }
            try? png.write(to: dir.appending(path: String(format: "%04d.png", frame)))
        }
    }
}
