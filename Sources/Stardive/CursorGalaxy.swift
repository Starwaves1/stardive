import AppKit
import StardiveCore

/// Claude's pointer as a picture of time: a galaxy-colored arrow, and stardust for what it does.
/// Everything is a function of the clock, so any moment can be drawn.
struct CursorGalaxy {
    static let cyan = RGBA(0.36, 0.93, 1), pink = RGBA(1, 0.48, 0.86), violet = RGBA(0.56, 0.38, 1)
    static let lilac = RGBA(0.80, 0.71, 1), cream = RGBA(1, 0.94, 0.68), night = RGBA(0.16, 0.09, 0.36)
    static let dust = [cyan, pink, lilac, cream, violet]
    /// How far any effect reaches from the tip.
    static let reach: CGFloat = 78
    static let arrowScale: CGFloat = 1.4
    static let dragLength: TimeInterval = 0.4

    /// With Reduce Motion on, no trail, stardust or twinkling: the arrow glides and a ring marks each action.
    var calm = false
    private(set) var glide = CursorGlide(from: .zero, to: .zero, start: 0)
    private var appeared: TimeInterval = 0
    private var action = CursorAction.move
    private var sparks: [Spark] = []
    private var rings: [Ring] = []
    private var constellation: Constellation?
    private var dice = Dice(state: 7)

    var tip: CGPoint { glide.to }

    /// `from` nil when the pointer is just appearing.
    mutating func move(from: CGPoint?, to: CGPoint, action: CursorAction?, at now: TimeInterval) {
        sparks.removeAll { $0.end < now }
        rings.removeAll { $0.end < now }
        if from == nil { appeared = now }
        self.action = action ?? .move
        glide = CursorGlide(from: from ?? to, to: to, start: now, length: action == .dragEnd ? Self.dragLength : CursorGlide.duration)
        let there = from == nil ? now + 0.08 : glide.end
        if !calm { trail() }
        act(at: there)
    }

    /// Until when something besides the arrow's twinkling moves.
    var busyUntil: TimeInterval {
        max(glide.end + 0.35, appeared + 0.3, sparks.map(\.end).max() ?? 0, rings.map(\.end).max() ?? 0, constellation?.end ?? 0)
    }

    // MARK: What each action throws

    private mutating func trail() {
        let distance = hypot(glide.to.x - glide.from.x, glide.to.y - glide.from.y)
        guard distance > 24 else { return }
        let count = min(Int(distance / 13), 46)
        for i in 0..<count {
            let when = glide.start + glide.length * pow(Double(i) / Double(count), 1.6)
            let p = glide.position(at: when)
            sparks.append(Spark(shape: i % 3 == 0 ? .star : .mote, center: CGPoint(x: p.x + dice.roll(-7...7), y: p.y + dice.roll(-7...7)),
                                born: when, life: dice.roll(0.35...0.85), angle: dice.roll(0...6.28), from: 0, to: dice.roll(4...15),
                                drift: CGVector(dx: 0, dy: dice.roll(4...16)), size: dice.roll(2...5.2), color: dice.pick(Self.dust)))
        }
    }

    private mutating func act(at t: TimeInterval) {
        let p = glide.to
        switch action {
        case .move: break
        case .click: burst(p, t, stars: 11, out: 36, hearts: 1)
        case .doubleClick:
            burst(p, t, stars: 9, out: 27, hearts: 1)
            burst(p, t + 0.14, stars: 12, out: 44, hearts: 1)
        case .rightClick:
            rings.append(Ring(center: p, born: t, life: 0.6, from: 5, to: 25))
            guard !calm else { return }
            sparks.append(Spark(shape: .moon, center: CGPoint(x: p.x - 3, y: p.y - 7), born: t, life: 0.95, angle: -.pi / 2, from: 0, to: 21,
                                size: 11, color: Self.cream, spin: -0.5))
            for i in 0..<7 {
                sparks.append(Spark(shape: i % 2 == 0 ? .star : .mote, center: p, born: t + Double(i) * 0.025, life: 0.85,
                                    angle: Double(i) / 7 * 2 * .pi, swirl: 2.6, from: 12, to: 27, size: dice.roll(3...5), color: Self.dust[i % 5]))
            }
        case .scrollUp: shower(p, t, toward: -.pi / 2)
        case .scrollDown: shower(p, t, toward: .pi / 2)
        case .scrollLeft: shower(p, t, toward: .pi)
        case .scrollRight: shower(p, t, toward: 0)
        case .dragStart:
            // Gravity: the stars fall in to the point it grabs.
            rings.append(Ring(center: p, born: t, life: 0.5, from: 34, to: 6))
            guard !calm else { return }
            for i in 0..<14 {
                sparks.append(Spark(shape: i % 3 == 0 ? .mote : .star, center: p, born: t + dice.roll(0...0.12), life: dice.roll(0.4...0.6),
                                    angle: Double(i) / 14 * 2 * .pi, swirl: 2.2, from: dice.roll(32...48), to: 3, size: dice.roll(3...6),
                                    color: Self.dust[i % 5]))
            }
        case .dragEnd:
            if !calm { constellation = Constellation(along: glide, dice: &dice) }
            burst(p, t, stars: 8, out: 30, hearts: 1)
        }
    }

    /// A tiny supernova: a galaxy ring, swirling stars and a heart that floats off.
    private mutating func burst(_ p: CGPoint, _ t: TimeInterval, stars: Int, out: Double, hearts: Int) {
        rings.append(Ring(center: p, born: t, life: 0.55, from: 5, to: out * 0.8))
        guard !calm else { return }
        sparks.append(Spark(shape: .glow, center: p, born: t, life: 0.3, angle: 0, from: 0, to: 0, size: out * 0.62, color: Self.pink))
        for i in 0..<stars {
            sparks.append(Spark(shape: i % 3 == 2 ? .mote : .star, center: p, born: t, life: dice.roll(0.5...0.8),
                                angle: (Double(i) + dice.roll(-0.25...0.25)) / Double(stars) * 2 * .pi, swirl: 0.9, from: 13, to: out * dice.roll(0.75...1.15),
                                size: dice.roll(3.5...7), color: Self.dust[i % 5], spin: dice.roll(-1.5...1.5)))
        }
        for _ in 0..<hearts {
            sparks.append(Spark(shape: .heart, center: CGPoint(x: p.x - 9, y: p.y - 6), born: t + 0.05, life: 0.95, angle: dice.roll(-2.2 ... -1.7), from: 0, to: 30,
                                size: 6.5, color: Self.pink, spin: dice.roll(-0.4...0.4)))
        }
    }

    /// Shooting stars falling the way the page scrolls.
    private mutating func shower(_ p: CGPoint, _ t: TimeInterval, toward angle: Double) {
        guard !calm else { return rings.append(Ring(center: p, born: t, life: 0.5, from: 5, to: 24)) }
        for i in 0..<8 {
            let side = (Double(i) - 3.5) * 8 + dice.roll(-3...3), back = dice.roll(20...36)
            let start = CGPoint(x: p.x - cos(angle) * back - sin(angle) * side, y: p.y - sin(angle) * back + cos(angle) * side)
            sparks.append(Spark(shape: .comet, center: start, born: t + dice.roll(0...0.28), life: dice.roll(0.4...0.6), angle: angle,
                                from: 0, to: dice.roll(48...66), size: dice.roll(3.4...5.2), color: Self.dust[i % 5]))
        }
    }

    // MARK: Drawing, in a flipped context whose origin is global `origin`

    func draw(_ ctx: CGContext, origin: CGPoint, at t: TimeInterval) {
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.translateBy(x: -origin.x, y: -origin.y)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        if !calm { drawRibbon(ctx, t) }
        constellation?.draw(ctx, t)
        for ring in rings { ring.draw(ctx, t) }
        for spark in sparks where spark.shape == .glow { spark.draw(ctx, t) }
        drawArrow(ctx, at: glide.position(at: t), t)
        for spark in sparks where spark.shape != .glow { spark.draw(ctx, t) }
    }

    /// The comet tail behind a glide: thin and faint at its end, gone as the arrow settles.
    private func drawRibbon(_ ctx: CGContext, _ t: TimeInterval) {
        let head = glide.position(at: t), tail = glide.position(at: t - 0.09)
        let length = hypot(head.x - tail.x, head.y - tail.y)
        guard length > 3, let sky = Self.gradient([Self.cyan.with(alpha: 0.85), Self.violet.with(alpha: 0.5), Self.pink.with(alpha: 0)]) else { return }
        let across = CGVector(dx: -(head.y - tail.y) / length, dy: (head.x - tail.x) / length), half = min(length / 12, 4.5)
        ctx.saveGState()
        ctx.move(to: tail)
        ctx.addLine(to: CGPoint(x: head.x + across.dx * half, y: head.y + across.dy * half))
        ctx.addLine(to: CGPoint(x: head.x - across.dx * half, y: head.y - across.dy * half))
        ctx.closePath()
        ctx.clip()
        ctx.drawLinearGradient(sky, start: head, end: tail, options: [])
        ctx.restoreGState()
    }

    private func drawArrow(_ ctx: CGContext, at tip: CGPoint, _ t: TimeInterval) {
        let offsets: [(CGFloat, CGFloat)] = [(0, 0), (0, 20.5), (5.2, 16.2), (8.8, 23.6), (12.4, 22), (8.9, 14.8), (15.2, 14.8)]
        let path = CGMutablePath()
        path.addLines(between: offsets.map { CGPoint(x: $0.0, y: $0.1) })
        path.closeSubpath()
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.translateBy(x: tip.x, y: tip.y)
        let scale = Self.arrowScale * Self.pop((t - appeared) / 0.28) * squash(t)
        ctx.scaleBy(x: scale, y: scale)
        ctx.addPath(path)
        ctx.setLineWidth(8)
        ctx.setStrokeColor(Self.violet.with(alpha: 0.22).cgColor)
        ctx.strokePath()
        ctx.addPath(path)
        ctx.setLineWidth(5)
        ctx.setStrokeColor(Self.night.with(alpha: 0.55).cgColor)
        ctx.strokePath()
        ctx.addPath(path)
        ctx.setLineWidth(3.6)
        ctx.setStrokeColor(.white)
        ctx.strokePath()
        ctx.addPath(path)
        ctx.clip()
        if let sky = Self.gradient([Self.cyan, Self.violet, Self.pink]) {
            ctx.drawLinearGradient(sky, start: .zero, end: CGPoint(x: 11, y: 23), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }
        for (x, y, size, phase) in [(3.4, 9.5, 2.6, 0.0), (6.6, 13.2, 1.7, 2.1), (9.4, 19.6, 1.5, 4.2)] {
            let twinkle = calm ? 0.9 : 0.55 + 0.45 * sin(t * 3.4 + phase)
            ctx.addPath(Self.star(CGPoint(x: x, y: y), size, turn: 0))
            ctx.setFillColor(CGColor(gray: 1, alpha: twinkle))
            ctx.fillPath()
        }
    }

    /// A press: in, a little too far out, and back.
    private func squash(_ t: TimeInterval) -> CGFloat {
        guard action != .move else { return 1 }
        let p = (t - glide.end) / 0.34
        return p > 0 && p < 1 ? 1 - 0.26 * sin(p * .pi * 2) * (1 - p) : 1
    }

    // MARK: Shapes

    struct Spark {
        enum Shape { case star, mote, heart, moon, comet, glow }
        var shape: Shape
        var center: CGPoint
        var born: TimeInterval
        var life: TimeInterval
        var angle: Double
        var swirl = 0.0
        var from: Double
        var to: Double
        var drift = CGVector.zero
        var size: Double
        var color: RGBA
        var spin = 0.0

        var end: TimeInterval { born + life }

        func draw(_ ctx: CGContext, _ t: TimeInterval) {
            let p = (t - born) / life
            guard p >= 0, p < 1 else { return }
            // Falling in speeds up; flying out slows down.
            let eased = to < from ? p * p : 1 - pow(1 - p, 2.4)
            let turn = angle + swirl * eased, out = from + (to - from) * eased
            let at = CGPoint(x: center.x + cos(turn) * out + drift.dx * p, y: center.y + sin(turn) * out + drift.dy * p)
            let fade = min(p / 0.08, 1) * min((1 - p) / 0.45, 1)
            let twinkle = shape == .star || shape == .mote ? 0.8 + 0.2 * sin(t * 22 + angle * 9) : 1
            let grown = size * min(p / 0.15, 1) * (shape == .star || shape == .mote ? 0.45 + 0.55 * (1 - p) : 1)
            ctx.setAlpha(fade * twinkle)
            defer { ctx.setAlpha(1) }
            switch shape {
            case .glow:
                guard let light = CursorGalaxy.gradient([RGBA(1, 1, 1, 0.9), color.with(alpha: 0.55), CursorGalaxy.violet.with(alpha: 0)]) else { return }
                ctx.drawRadialGradient(light, startCenter: at, startRadius: 0, endCenter: at, endRadius: size * (0.5 + 0.5 * eased), options: [])
            case .mote: edged(ctx, CGPath(ellipseIn: CGRect(x: at.x - grown / 2, y: at.y - grown / 2, width: grown, height: grown), transform: nil))
            case .star: edged(ctx, CursorGalaxy.star(at, grown * 1.25, turn: spin * p))
            case .heart: edged(ctx, CursorGalaxy.heart(at, grown * (1 + 0.12 * sin(p * 18)), turn: spin * p))
            case .moon: edged(ctx, CursorGalaxy.moon(at, grown * 0.8, turn: spin * eased))
            case .comet:
                let length = 26 * sin(min(p * 1.4, 1) * .pi / 2)
                for i in 0..<8 {
                    let k = Double(i) / 8
                    ctx.setStrokeColor(color.with(alpha: 0.8 * (1 - k)).cgColor)
                    ctx.setLineWidth(size * 0.62 * (1 - k) + 0.4)
                    ctx.move(to: CGPoint(x: at.x - cos(angle) * length * k, y: at.y - sin(angle) * length * k))
                    ctx.addLine(to: CGPoint(x: at.x - cos(angle) * length * (k + 0.125), y: at.y - sin(angle) * length * (k + 0.125)))
                    ctx.strokePath()
                }
                edged(ctx, CursorGalaxy.star(at, size * 1.2, turn: p * 2))
            }
        }

        /// A dark rim keeps pale stars readable on white pages; a soft one of its own color makes it glow on dark.
        private func edged(_ ctx: CGContext, _ path: CGPath) {
            ctx.addPath(path)
            ctx.setLineWidth(4.5)
            ctx.setStrokeColor(color.with(alpha: 0.28).cgColor)
            ctx.strokePath()
            ctx.addPath(path)
            ctx.setLineWidth(1.5)
            ctx.setStrokeColor(CursorGalaxy.violet.with(alpha: 0.7).cgColor)
            ctx.strokePath()
            ctx.addPath(path)
            ctx.setFillColor(color.cgColor)
            ctx.fillPath()
        }
    }

    /// A tilted galaxy ring whose color runs around it.
    struct Ring {
        var center: CGPoint
        var born: TimeInterval
        var life: TimeInterval
        var from: Double
        var to: Double

        var end: TimeInterval { born + life }

        func draw(_ ctx: CGContext, _ t: TimeInterval) {
            let p = (t - born) / life
            guard p >= 0, p < 1 else { return }
            let radius = from + (to - from) * (1 - pow(1 - p, 2.2)), pieces = 28
            let tilt = CGAffineTransform(translationX: center.x, y: center.y).rotated(by: -0.4 + p * 0.5).scaledBy(x: 1.18, y: 0.8)
            func point(_ i: Int) -> CGPoint {
                let a = Double(i) / Double(pieces) * 2 * .pi
                return CGPoint(x: cos(a) * radius, y: sin(a) * radius).applying(tilt)
            }
            for i in 0..<pieces {
                let around = 0.5 + 0.5 * sin(Double(i) / Double(pieces) * 2 * .pi + p * 5)
                ctx.setStrokeColor(CursorGalaxy.blend(around).with(alpha: 0.95 * pow(1 - p, 0.8)).cgColor)
                ctx.setLineWidth((1 + 2.6 * around) * (1 - p * 0.6))
                ctx.move(to: point(i))
                ctx.addLine(to: point(i + 1))
                ctx.strokePath()
            }
        }
    }

    /// A drag draws itself among the stars.
    struct Constellation {
        private var nodes: [(at: CGPoint, born: TimeInterval, size: Double)] = []
        let end: TimeInterval

        init(along glide: CursorGlide, dice: inout Dice) {
            end = glide.end + 1.1
            let distance = hypot(glide.to.x - glide.from.x, glide.to.y - glide.from.y)
            let count = min(max(Int(distance / 58), 2), 14)
            for i in 0...count {
                let when = glide.start + glide.length * (1 - pow(1 - Double(i) / Double(count), 1 / 3.0))
                let p = glide.position(at: when), loose = i == 0 || i == count ? 0 : 13.0
                nodes.append((CGPoint(x: p.x + dice.roll(-loose...loose), y: p.y + dice.roll(-loose...loose)), when, dice.roll(5...8.5)))
            }
        }

        func draw(_ ctx: CGContext, _ t: TimeInterval) {
            guard t < end else { return }
            let fade = min((end - t) / 0.6, 1)
            for (a, b) in zip(nodes, nodes.dropFirst()) where b.born <= t {
                for (width, color) in [(3.5, CursorGalaxy.violet.with(alpha: 0.35 * fade)), (1.3, CursorGalaxy.lilac.with(alpha: 0.95 * fade))] {
                    ctx.setStrokeColor(color.cgColor)
                    ctx.setLineWidth(width)
                    ctx.move(to: a.at)
                    ctx.addLine(to: b.at)
                    ctx.strokePath()
                }
            }
            for (i, node) in nodes.enumerated() where node.born <= t {
                let twinkle = 1 + 0.18 * sin(t * 9 + Double(i) * 1.7)
                let star = CursorGalaxy.star(node.at, node.size * CursorGalaxy.pop((t - node.born) / 0.25) * twinkle, turn: 0)
                ctx.setAlpha(fade)
                ctx.addPath(star)
                ctx.setLineWidth(2)
                ctx.setStrokeColor(CursorGalaxy.violet.with(alpha: 0.75).cgColor)
                ctx.strokePath()
                ctx.addPath(star)
                ctx.setFillColor(CursorGalaxy.dust[i % 4].cgColor)
                ctx.fillPath()
                ctx.setAlpha(1)
            }
        }
    }

    /// Repeatable chance.
    struct Dice {
        var state: UInt64

        mutating func roll(_ range: ClosedRange<Double>) -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return range.lowerBound + (range.upperBound - range.lowerBound) * Double(state >> 33) / Double(1 << 31)
        }

        mutating func pick(_ colors: [RGBA]) -> RGBA { colors[Int(roll(0...0.999) * Double(colors.count))] }
    }

    static func star(_ c: CGPoint, _ r: Double, turn: Double) -> CGPath {
        let path = CGMutablePath()
        func at(_ i: Double, _ radius: Double) -> CGPoint {
            let a = turn - .pi / 2 + i * .pi / 4
            return CGPoint(x: c.x + cos(a) * radius, y: c.y + sin(a) * radius)
        }
        path.move(to: at(0, r))
        for i in 0..<4 { path.addQuadCurve(to: at(Double(i * 2 + 2), r), control: at(Double(i * 2 + 1), r * 0.2)) }
        path.closeSubpath()
        return path
    }

    static func heart(_ c: CGPoint, _ r: Double, turn: Double) -> CGPath {
        var place = CGAffineTransform(translationX: c.x, y: c.y).rotated(by: turn).scaledBy(x: r, y: r)
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 0, y: 0.95))
        path.addCurve(to: CGPoint(x: 0, y: -0.4), control1: CGPoint(x: -1.7, y: -0.15), control2: CGPoint(x: -0.75, y: -1.35))
        path.addCurve(to: CGPoint(x: 0, y: 0.95), control1: CGPoint(x: 0.75, y: -1.35), control2: CGPoint(x: 1.7, y: -0.15))
        path.closeSubpath()
        return path.copy(using: &place) ?? path
    }

    static func moon(_ c: CGPoint, _ r: Double, turn: Double) -> CGPath {
        var place = CGAffineTransform(translationX: c.x, y: c.y).rotated(by: turn).scaledBy(x: r, y: r)
        let full = CGPath(ellipseIn: CGRect(x: -1, y: -1, width: 2, height: 2), transform: nil)
        let bite = CGPath(ellipseIn: CGRect(x: -0.35, y: -1.15, width: 1.75, height: 1.75), transform: nil)
        return full.subtracting(bite).copy(using: &place) ?? full
    }

    /// 0 to 1 with a small overshoot.
    static func pop(_ p: Double) -> Double {
        let p = min(max(p, 0), 1)
        return 1 + 2.7 * pow(p - 1, 3) + 1.7 * pow(p - 1, 2)
    }

    /// Cyan through violet to pink.
    static func blend(_ k: Double) -> RGBA {
        k < 0.5 ? cyan.mixed(with: violet, by: k * 2) : violet.mixed(with: pink, by: k * 2 - 1)
    }

    static func gradient(_ colors: [RGBA]) -> CGGradient? {
        CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors.map(\.cgColor) as CFArray, locations: nil)
    }
}
