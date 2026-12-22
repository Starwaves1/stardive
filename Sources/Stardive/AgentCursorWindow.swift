import AppKit
import StardiveCore

/// Claude's own pointer: a small click-through window that glides to each point Claude acts on, ripples when it clicks,
/// scrolls or grabs, and fades after `CursorGlide.idleFade` quiet. The user's pointer stays the user's. Left out of Claude's screenshots
/// by title, like the reply bubble, and out of the settle stream with the rest of the Stardive app.
@MainActor
final class AgentCursorWindow {
    private let window = OverlayWindow.make(frame: .zero, title: Replies.cursorTitle)
    private let view = AgentCursorView(frame: NSRect(origin: .zero, size: AgentCursorView.size))
    private var glide: CursorGlide?
    private var arrival: CursorAction?
    private var ticker: Timer?
    private var idle: Timer?
    private var shown = false

    init() {
        window.contentView = view
        window.alphaValue = 0
    }

    func move(to point: CGPoint, action: CursorAction?) {
        let now = ProcessInfo.processInfo.systemUptime
        let from = shown ? (glide?.position(at: now) ?? view.tip) : point
        glide = CursorGlide(from: from, to: point, start: now)
        arrival = action
        view.tint = ThemeNow.theme.accent(for: NSScreen.displayID(holding: CGRect(origin: point, size: CGSize(width: 1, height: 1))))
        place(from)
        if !shown {
            shown = true
            window.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { $0.duration = 0.12; window.animator().alphaValue = 1 }
        }
        tick()
        idle?.invalidate()
        idle = Timer.scheduledTimer(withTimeInterval: CursorGlide.idleFade, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.hide() }
        }
    }

    func hide() {
        idle?.invalidate()
        ticker?.invalidate()
        (idle, ticker, glide, arrival) = (nil, nil, nil, nil)
        guard shown else { return }
        shown = false
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.25; window.animator().alphaValue = 0 }) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.shown else { return }
                self.window.orderOut(nil)
                self.view.ripple = nil
            }
        }
    }

    /// Advances the glide and the ripple; runs at display rate only while one of them moves.
    private func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        if let glide {
            place(glide.position(at: now))
            if glide.isDone(at: now) {
                self.glide = nil
                if arrival?.ripples == true { view.ripple = now }
                arrival = nil
            }
        }
        if let ripple = view.ripple, now - ripple >= AgentCursorView.rippleDuration { view.ripple = nil }
        view.now = now
        let moving = glide != nil || view.ripple != nil
        if moving, ticker == nil {
            let timer = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
            RunLoop.main.add(timer, forMode: .common)
            ticker = timer
        } else if !moving {
            ticker?.invalidate()
            ticker = nil
        }
    }

    private func place(_ tip: CGPoint) {
        view.tip = tip
        let o = AgentCursorView.tipOffset
        let frame = CGRect(origin: CGPoint(x: tip.x - o.x, y: tip.y - o.y), size: AgentCursorView.size)
        window.setFrame(NSScreen.cocoaRect(frame), display: false)
    }
}

/// The pointer in Stardive's accent with a white outline and soft shadow, a "Stardive" pill below-right of its tip, and
/// a ring that spreads from the tip on arrival.
final class AgentCursorView: NSView {
    /// Room for the ripple above and left of the tip, and for the pill below and right of it.
    static let size = CGSize(width: 160, height: 90)
    static let tipOffset = CGPoint(x: 30, y: 30)
    static let rippleDuration: TimeInterval = 0.45

    var tint = RGBA(0.04, 0.52, 1) { didSet { needsDisplay = true } }
    /// Where the tip is, in global top-left points.
    var tip = CGPoint.zero
    /// When the current ripple began (system uptime), if one is spreading.
    var ripple: TimeInterval? { didSet { needsDisplay = true } }
    var now: TimeInterval = 0 { didSet { if ripple != nil { needsDisplay = true } } }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let o = Self.tipOffset
        if let ripple {
            let p = min(max((now - ripple) / Self.rippleDuration, 0), 1)
            let eased = 1 - pow(1 - p, 2)
            let radius = 5 + 21 * eased
            let ring = CGRect(x: o.x - radius, y: o.y - radius, width: radius * 2, height: radius * 2)
            ctx.setStrokeColor(tint.with(alpha: 0.9 * (1 - p)).cgColor)
            ctx.setFillColor(tint.with(alpha: 0.18 * (1 - p)).cgColor)
            ctx.setLineWidth(2.5)
            ctx.fillEllipse(in: ring)
            ctx.strokeEllipse(in: ring)
        }
        drawPointer(ctx, at: o)
        drawBadge(at: CGPoint(x: o.x + 13, y: o.y + 23))
    }

    private func drawPointer(_ ctx: CGContext, at tip: CGPoint) {
        let offsets: [(CGFloat, CGFloat)] = [(0, 0), (0, 21), (5.2, 16.2), (8.8, 24.2), (12.4, 22.6), (8.9, 14.8), (15.6, 14.8)]
        let outline = offsets.map { CGPoint(x: tip.x + $0.0, y: tip.y + $0.1) }
        let path = CGMutablePath()
        path.addLines(between: outline)
        path.closeSubpath()
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -1.5), blur: 3.5, color: CGColor(gray: 0, alpha: 0.45))
        ctx.addPath(path)
        ctx.setFillColor(tint.with(alpha: 1).cgColor)
        ctx.fillPath()
        ctx.restoreGState()
        ctx.addPath(path)
        ctx.setStrokeColor(.white)
        ctx.setLineWidth(1.6)
        ctx.setLineJoin(.round)
        ctx.strokePath()
    }

    private func drawBadge(at origin: CGPoint) {
        let text = NSAttributedString(string: "Stardive", attributes: [
            .font: NSFont.systemFont(ofSize: 10.5, weight: .semibold),
            .foregroundColor: tint.isDark ? NSColor.white : NSColor.black,
        ])
        let size = text.size()
        let pill = CGRect(x: origin.x, y: origin.y, width: size.width + 14, height: 17)
        let shape = NSBezierPath(roundedRect: pill, xRadius: 8.5, yRadius: 8.5)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        shadow.shadowBlurRadius = 3
        shadow.shadowColor = NSColor(white: 0, alpha: 0.35)
        shadow.set()
        NSColor(cgColor: tint.with(alpha: 1).cgColor)?.setFill()
        shape.fill()
        NSGraphicsContext.restoreGraphicsState()
        NSColor.white.withAlphaComponent(0.9).setStroke()
        shape.lineWidth = 1
        shape.stroke()
        text.draw(at: CGPoint(x: pill.minX + 7, y: pill.midY - size.height / 2))
    }
}
