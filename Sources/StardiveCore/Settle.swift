import CoreGraphics
import Foundation

/// The settle stream's 64×40 grid of cells, and which of them a frame's dirty rects touch.
public enum DirtyCells {
    public static let columns = 64
    public static let rows = 40

    /// Cells touched by `rects`. SCK reports dirty rects for the frame it delivers; if they don't fit the 64×40
    /// output they are taken to be in the source display's points (or, if bigger still, its pixels) and scaled.
    public static func cells(_ rects: [CGRect], display points: CGSize, scale: Double) -> Set<Int> {
        let extent = rects.reduce(CGSize.zero) { CGSize(width: max($0.width, $1.maxX), height: max($0.height, $1.maxY)) }
        let source: CGSize
        if extent.width <= CGFloat(columns) + 1, extent.height <= CGFloat(rows) + 1 {
            source = CGSize(width: columns, height: rows)
        } else if extent.width <= points.width + 1, extent.height <= points.height + 1 {
            source = points
        } else {
            source = CGSize(width: points.width * scale, height: points.height * scale)
        }
        return cells(in: rects, source: source)
    }

    /// Cells covering `rects` given in a coordinate space of size `source`.
    public static func cells(in rects: [CGRect], source: CGSize) -> Set<Int> {
        let (sx, sy) = (CGFloat(columns) / source.width, CGFloat(rows) / source.height)
        var out = Set<Int>()
        for r in rects where !r.isEmpty {
            let x0 = max(0, Int((r.minX * sx).rounded(.down))), x1 = min(columns - 1, Int((r.maxX * sx).rounded(.up)) - 1)
            let y0 = max(0, Int((r.minY * sy).rounded(.down))), y1 = min(rows - 1, Int((r.maxY * sy).rounded(.up)) - 1)
            guard x0 <= x1, y0 <= y1 else { continue }
            for y in y0...y1 { for x in x0...x1 { out.insert(y * columns + x) } }
        }
        return out
    }

    /// The cell holding `point`, given in a coordinate space of size `source`; nil outside it.
    public static func cell(at point: CGPoint, source: CGSize) -> Int? {
        guard source.width > 0, source.height > 0 else { return nil }
        let x = Int((point.x * CGFloat(columns) / source.width).rounded(.down))
        let y = Int((point.y * CGFloat(rows) / source.height).rounded(.down))
        guard (0..<columns).contains(x), (0..<rows).contains(y) else { return nil }
        return y * columns + x
    }

    /// Whether two cells are within `radius` cells of each other on both axes.
    public static func near(_ a: Int, _ b: Int, radius: Int) -> Bool {
        abs(a % columns - b % columns) <= radius && abs(a / columns - b / columns) <= radius
    }
}

/// Whether a background input visibly landed: a cell in `focus` that wasn't animating before it changed. A click must
/// change a cell within `radius` of its own, or `spread` cells or more anywhere in the window, so one distant caret blink
/// (when the animation history was too cold to know it) never passes for a click landing.
public struct BackgroundProbe: Sendable, Equatable {
    public static let radius = 2
    public static let spread = 3

    private let animated: Set<Int>
    private let focus: Set<Int>?
    private let target: Int?
    private var fresh = Set<Int>()
    private var unknown = false

    /// `before`: the dirty cells of each idle frame before the input. `target`: the clicked cell; nil for a scroll,
    /// where any fresh cell counts.
    public init(before: [Set<Int>] = [], focus: Set<Int>? = nil, target: Int? = nil) {
        var counts: [Int: Int] = [:]
        for frame in before { for cell in frame { counts[cell, default: 0] += 1 } }
        animated = Set(counts.filter { $0.value >= Settler.animatedAfter }.keys)
        self.focus = focus
        self.target = target
    }

    /// A frame with unknown extent: everything may have changed.
    public mutating func changed() { unknown = true }

    public mutating func frame(_ cells: Set<Int>) {
        let relevant = focus.map { cells.intersection($0) } ?? cells
        fresh.formUnion(relevant.subtracting(animated))
    }

    public var landed: Bool {
        if unknown { return true }
        guard let target else { return !fresh.isEmpty }
        return fresh.count >= Self.spread || fresh.contains { DirtyCells.near($0, target, radius: Self.radius) }
    }
}

/// When the screen has settled after an action: no new change for `quiet`, at least `minimum` after the action,
/// giving up at `cap`. Times are seconds since the action. Cells that kept changing just before the action (a caret,
/// a spinner, a video, a rotating ad) are animation and don't count; after `smallAfter`, frames touching only
/// `smallCells` or fewer new cells don't either.
public struct Settler: Sendable, Equatable {
    public static let minimum = 0.12
    public static let quiet = 0.1
    public static let cap = 1.5
    /// How long an action waits when the change signal is unavailable.
    public static let fallback = 0.4
    public static let smallAfter = 0.3
    public static let smallCells = 3
    /// A cell dirty in this many frames before the action is animation.
    public static let animatedAfter = 3

    public enum Outcome: Sendable, Equatable {
        case waiting
        case settled(after: Double, ignored: Int)
        case stillChanging(ignored: Int)
        /// The change stream couldn't start (e.g. Screen Recording needs re-approval); only the minimum wait happened.
        case unavailable(String)
    }

    private var lastChange = 0.0
    /// Something other than animation changed since the action.
    public private(set) var sawChange = false
    private let animated: Set<Int>
    private let focus: Set<Int>?
    private var ignored = Set<Int>()

    /// `before`: the dirty cells of each frame in the moments before the action. `focus`: the front window's cells.
    public init(before: [Set<Int>] = [], focus: Set<Int>? = nil) {
        var counts: [Int: Int] = [:]
        for frame in before { for cell in frame { counts[cell, default: 0] += 1 } }
        animated = Set(counts.filter { $0.value >= Self.animatedAfter }.keys)
        self.focus = focus
    }

    /// A frame with unknown extent: everything may have changed.
    public mutating func changed(at t: Double) {
        sawChange = true
        lastChange = max(lastChange, t)
    }

    public mutating func frame(_ cells: Set<Int>, at t: Double) {
        let relevant = focus.map { cells.intersection($0) } ?? cells
        let moving = relevant.intersection(animated)
        ignored.formUnion(moving)
        let fresh = relevant.subtracting(moving)
        guard !fresh.isEmpty, !(t >= Self.smallAfter && fresh.count <= Self.smallCells) else { return }
        changed(at: t)
    }

    public func outcome(at t: Double) -> Outcome {
        if t >= Self.minimum, t - lastChange >= Self.quiet {
            return .settled(after: max(Self.minimum, lastChange + Self.quiet), ignored: ignored.count)
        }
        if t >= Self.cap { return .stillChanging(ignored: ignored.count) }
        return .waiting
    }

    public static func describe(_ outcome: Outcome) -> String {
        switch outcome {
        case .settled(let after, let ignored): "settled in \(Int((after * 1000).rounded())) ms" + note(ignored)
        case .stillChanging(let ignored): "still changing after \(cap) s" + note(ignored)
        case .unavailable: "waited \(Int(fallback * 1000)) ms (screen-change signal unavailable)"
        case .waiting: "waiting"
        }
    }

    private static func note(_ ignored: Int) -> String {
        ignored > 0 ? " (ignored animation in \(ignored) cell\(ignored == 1 ? "" : "s"))" : ""
    }
}

/// The dirty cells of frames seen while no action was settling, for telling animation from an action's effect.
/// An action takes what came since the last one ended and clears it, so its own changes never count as animation
/// for the next action.
public struct AnimationHistory: Sendable {
    public static let window: TimeInterval = 2
    private var frames: [(at: Date, cells: Set<Int>?)] = []

    public init() {}

    /// A frame that arrived while nothing was settling.
    public mutating func record(_ cells: Set<Int>?, at now: Date) {
        frames.append((now, cells))
        frames.removeAll { now.timeIntervalSince($0.at) > Self.window }
    }

    /// The idle frames before now, left in place for the action that follows.
    public func recent(at now: Date) -> [Set<Int>] {
        frames.filter { now.timeIntervalSince($0.at) <= Self.window }.compactMap(\.cells)
    }

    /// The idle frames before this action, then a clean slate.
    public mutating func actionStarted(at now: Date) -> [Set<Int>] {
        defer { frames = [] }
        return frames.filter { now.timeIntervalSince($0.at) <= Self.window }.compactMap(\.cells)
    }

    public mutating func clear() { frames = [] }
}
