import CoreGraphics
import Foundation

/// The settle stream's 64×40 grid of cells, and which of them changed between two frames.
public enum DirtyCells {
    public static let columns = 64
    public static let rows = 40

    /// The settle stream's pixels per cell, each way. At one pixel per cell (64×40) most typed characters fell between
    /// samples; at 8 even light grey 13 pt text shows (measured 2026-12-23).
    public static let pixels = 8
    /// How far a color channel must move for its pixel to count as changed.
    public static let threshold = 8

    /// Cells whose pixels differ between two BGRA frames of `columns * pixels` by `rows * pixels`. The stream's own dirty
    /// rects can't tell: on some displays every frame marks the whole screen (2418 cells marked, about 10 changed).
    public static func changed(from old: UnsafeRawBufferPointer, to new: UnsafeRawBufferPointer, bytesPerRow: Int) -> Set<Int> {
        let (cellBytes, height) = (pixels * 4, rows * pixels)
        guard old.count == new.count, new.count >= height * bytesPerRow, bytesPerRow >= columns * cellBytes,
              let a = old.baseAddress, let b = new.baseAddress
        else { return [] }
        var out = Set<Int>()
        for y in 0..<height {
            let row = y * bytesPerRow
            guard memcmp(a + row, b + row, columns * cellBytes) != 0 else { continue }
            for x in 0..<columns where !out.contains(y / pixels * columns + x) {
                let start = row + x * cellBytes
                guard memcmp(a + start, b + start, cellBytes) != 0 else { continue }
                if (start..<start + cellBytes).contains(where: { abs(Int(old[$0]) - Int(new[$0])) >= threshold }) {
                    out.insert(y / pixels * columns + x)
                }
            }
        }
        return out
    }

    /// Where the stream draws a display of size `source` in the grid: scaled to fit and centered, its shape kept, so a
    /// portrait display fills only a strip in the middle.
    private static func fit(_ source: CGSize) -> (scale: CGFloat, x: CGFloat, y: CGFloat) {
        let scale = min(CGFloat(columns) / source.width, CGFloat(rows) / source.height)
        return (scale, (CGFloat(columns) - source.width * scale) / 2, (CGFloat(rows) - source.height * scale) / 2)
    }

    /// Cells covering `rects` given in a coordinate space of size `source`.
    public static func cells(in rects: [CGRect], source: CGSize) -> Set<Int> {
        guard source.width > 0, source.height > 0 else { return [] }
        let fit = fit(source)
        var out = Set<Int>()
        for r in rects.map({ CGRect(x: $0.minX * fit.scale + fit.x, y: $0.minY * fit.scale + fit.y,
                                    width: $0.width * fit.scale, height: $0.height * fit.scale) }) where !r.isEmpty {
            let x0 = max(0, Int(r.minX.rounded(.down))), x1 = min(columns - 1, Int(r.maxX.rounded(.up)) - 1)
            let y0 = max(0, Int(r.minY.rounded(.down))), y1 = min(rows - 1, Int(r.maxY.rounded(.up)) - 1)
            guard x0 <= x1, y0 <= y1 else { continue }
            for y in y0...y1 { for x in x0...x1 { out.insert(y * columns + x) } }
        }
        return out
    }

    /// The cell holding `point`, given in a coordinate space of size `source`; nil outside it.
    public static func cell(at point: CGPoint, source: CGSize) -> Int? {
        guard source.width > 0, source.height > 0, point.x >= 0, point.y >= 0, point.x < source.width, point.y < source.height
        else { return nil }
        let fit = fit(source)
        let x = min(Int(point.x * fit.scale + fit.x), columns - 1)
        let y = min(Int(point.y * fit.scale + fit.y), rows - 1)
        return y * columns + x
    }

    /// The columns and rows `cells` span; nil when there are none.
    public static func span(of cells: Set<Int>) -> (columns: ClosedRange<Int>, rows: ClosedRange<Int>)? {
        let (xs, ys) = (cells.map { $0 % columns }, cells.map { $0 / columns })
        guard let left = xs.min(), let right = xs.max(), let top = ys.min(), let bottom = ys.max() else { return nil }
        return (left...right, top...bottom)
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

    /// `before`: the dirty cells of each idle frame before the input. `target`: the clicked cell; nil for a scroll,
    /// where any fresh cell counts.
    public init(before: [Set<Int>] = [], focus: Set<Int>? = nil, target: Int? = nil) {
        animated = Settler.animation(in: before)
        self.focus = focus
        self.target = target
    }

    public mutating func frame(_ cells: Set<Int>) {
        let relevant = focus.map { cells.intersection($0) } ?? cells
        fresh.formUnion(relevant.subtracting(animated))
    }

    public var landed: Bool {
        guard let target else { return !fresh.isEmpty }
        return fresh.count >= Self.spread || fresh.contains { DirtyCells.near($0, target, radius: Self.radius) }
    }

    /// Waits until `landed`, for `window` at most.
    public static func wait(upTo window: Duration, until landed: () -> Bool) async throws -> BackgroundOutcome {
        let deadline = ContinuousClock.now + window
        while !landed() {
            guard ContinuousClock.now < deadline else { return .unchanged }
            try await Task.sleep(for: .milliseconds(10))
        }
        return .changed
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
    /// How many frames changed each cell in the second half of the wait, when an action's own effect is mostly over.
    private var late: [Int: Int] = [:]
    /// Frames seen, and those whose changes restarted the wait: only for `capReport`.
    private var (frames, counted) = (0, 0)
    /// The cells that restarted the wait in its second half.
    private var holding = Set<Int>()

    /// What kept a settle from ending, for the log: counts and grid positions, never what the screen showed.
    public var capReport: String {
        let place = DirtyCells.span(of: holding).map {
            " in columns \($0.columns.lowerBound)-\($0.columns.upperBound), rows \($0.rows.lowerBound)-\($0.rows.upperBound)"
                + " of \(DirtyCells.columns)x\(DirtyCells.rows)"
        } ?? ""
        return "settle hit the \(Self.cap) s cap: \(counted) of \(frames) frames counted; \(holding.count) cells changing after "
            + "\(Self.cap / 2) s\(place); watching \(focus.map { "\($0.count) cells" } ?? "the whole display"); ignored \(ignored.count)"
    }

    /// What was still moving by itself: the next action's animation, before its own history builds up.
    public var moving: Set<Int> { ignored.union(late.filter { $0.value >= Self.animatedAfter }.keys) }

    /// `before`: the dirty cells of each frame in the moments before the action. `focus`: the front window's cells.
    public init(before: [Set<Int>] = [], focus: Set<Int>? = nil) {
        animated = Self.animation(in: before)
        self.focus = focus
    }

    /// The cells that kept changing over `frames`.
    fileprivate static func animation(in frames: [Set<Int>]) -> Set<Int> {
        var counts: [Int: Int] = [:]
        for frame in frames { for cell in frame { counts[cell, default: 0] += 1 } }
        return Set(counts.filter { $0.value >= animatedAfter }.keys)
    }

    private mutating func changed(at t: Double) {
        sawChange = true
        lastChange = max(lastChange, t)
    }

    public mutating func frame(_ cells: Set<Int>, at t: Double) {
        frames += 1
        let relevant = focus.map { cells.intersection($0) } ?? cells
        let moving = relevant.intersection(animated)
        ignored.formUnion(moving)
        if t >= Self.cap / 2 { for cell in relevant { late[cell, default: 0] += 1 } }
        let fresh = relevant.subtracting(moving)
        guard !fresh.isEmpty, !(t >= Self.smallAfter && fresh.count <= Self.smallCells) else { return }
        counted += 1
        if t >= Self.cap / 2 { holding.formUnion(fresh) }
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

    fileprivate static func note(_ ignored: Int) -> String {
        ignored > 0 ? " (ignored animation in \(ignored) cell\(ignored == 1 ? "" : "s"))" : ""
    }
}

/// When a wait for something slow is over: once the screen has changed and then stood still for `quiet`, else at `cap`.
/// Until something changes it never ends early, so a load that hasn't begun gets the whole wait. Times are seconds since
/// the wait began. Animation from before the wait doesn't count, as in `Settler`.
public struct AdaptiveWaiter: Sendable, Equatable {
    /// Longer than `Settler.quiet`: a page pauses between its stages.
    public static let quiet = 0.3
    /// The quiet needed while only `Settler.smallCells` or fewer cells have changed at a time. That may be a caret the
    /// animation history was too cold to know, and this outlasts its half-second between blinks, so it never ends a wait.
    public static let smallQuiet = 0.7

    public enum Outcome: Sendable, Equatable {
        case waiting
        case settled(after: Double, ignored: Int)
        case unchanged(after: Double, ignored: Int)
        case stillChanging(after: Double, ignored: Int)
        /// The change stream couldn't start; the whole wait happened.
        case unavailable(String)
    }

    private let cap: Double
    private let quiet: Double
    private let minimum: Double
    private let animated: Set<Int>
    private let focus: Set<Int>?
    private var lastChange = 0.0
    /// Something other than animation changed since the wait began.
    public private(set) var sawChange = false
    private var sawLargeChange = false
    private var ignored = Set<Int>()
    /// How many frames changed each cell at the end of the wait, over as long as `Settler` looks at.
    private var late: [Int: Int] = [:]

    /// What was still moving by itself: the next action's animation, before its own history builds up.
    public var moving: Set<Int> { ignored.union(late.filter { $0.value >= Settler.animatedAfter }.keys) }

    /// `cap`: the longest wait, 0.1 to 10 s. `before`: the dirty cells of each frame in the moments before the wait.
    /// `focus`: the cells of the window being waited on.
    public init(cap: Double, quiet: Double = Self.quiet, minimum: Double = Settler.minimum, before: [Set<Int>] = [], focus: Set<Int>? = nil) {
        self.cap = min(max(cap, 0.1), 10)
        self.quiet = quiet
        self.minimum = minimum
        animated = Settler.animation(in: before)
        self.focus = focus
    }

    public mutating func frame(_ cells: Set<Int>, at t: Double) {
        let relevant = focus.map { cells.intersection($0) } ?? cells
        let moving = relevant.intersection(animated)
        ignored.formUnion(moving)
        if t >= cap - Settler.cap / 2 { for cell in relevant { late[cell, default: 0] += 1 } }
        let fresh = relevant.subtracting(moving)
        guard !fresh.isEmpty else { return }
        sawChange = true
        if fresh.count > Settler.smallCells { sawLargeChange = true }
        lastChange = max(lastChange, t)
    }

    public func outcome(at t: Double) -> Outcome {
        let settled = max(minimum, lastChange + (sawLargeChange ? quiet : max(quiet, Self.smallQuiet)))
        // A look that comes late must not report a wait longer than `cap`.
        if sawChange, settled <= cap, t >= settled { return .settled(after: settled, ignored: ignored.count) }
        guard t >= cap else { return .waiting }
        return sawChange ? .stillChanging(after: cap, ignored: ignored.count) : .unchanged(after: cap, ignored: ignored.count)
    }

    public static func describe(_ outcome: Outcome) -> String {
        func ms(_ seconds: Double) -> Int { Int((seconds * 1000).rounded()) }
        return switch outcome {
        case .settled(let after, let ignored): "changed and settled in \(ms(after)) ms" + Settler.note(ignored)
        case .unchanged(let after, let ignored): "no change in \(ms(after)) ms" + Settler.note(ignored)
        case .stillChanging(let after, let ignored): "still changing after \(ms(after)) ms" + Settler.note(ignored)
        case .unavailable: "waited it all (screen-change signal unavailable)"
        case .waiting: "waiting"
        }
    }
}

/// The changed cells of frames seen while no action was running, for telling animation from an action's effect.
/// `freeze` marks an action's start: what comes after is its own doing and is left out, until `actionStarted` hands what
/// came before to its settle and starts a clean slate.
public struct AnimationHistory: Sendable {
    public static let window: TimeInterval = 2
    private var frames: [(at: Date, cells: Set<Int>?)] = []
    private var frozenAt: Date?
    /// Frames before this are the doing of an action whose settle was skipped.
    private var ownUntil = Date.distantPast

    public init() {}

    /// A frame that arrived while nothing was settling.
    public mutating func record(_ cells: Set<Int>?, at now: Date) {
        guard frozenAt == nil, now >= ownUntil else { return }
        frames.append((now, cells))
        frames.removeAll { now.timeIntervalSince($0.at) > Self.window }
    }

    public var isFrozen: Bool { frozenAt != nil }

    /// An action is about to run.
    public mutating func freeze(at now: Date) { frozenAt = now }

    /// An action that began at `start` ended, and no settle follows. What changed since, and for as long as a settle would
    /// have watched, is its own doing. Kept, the fade of a clicked field would pass for animation, and hide the typing after it.
    public mutating func skippedSettle(since start: Date, at now: Date) {
        frames.removeAll { $0.at >= start }
        ownUntil = now + Settler.cap
    }

    /// The idle frames before now, or before the action under way, left in place for its settle.
    public func recent(at now: Date) -> [Set<Int>] {
        let end = frozenAt ?? now
        return frames.filter { end.timeIntervalSince($0.at) <= Self.window }.compactMap(\.cells)
    }

    /// The idle frames before this action, then a clean slate.
    public mutating func actionStarted(at now: Date) -> [Set<Int>] {
        defer {
            clear()
            ownUntil = .distantPast
        }
        return recent(at: now)
    }

    /// A settle ended. What it gave up on was still moving, so it counts as animation from the start. A screen that went
    /// still leaves nothing: a page that only took long to paint would hide the next action's changes.
    public mutating func settled(_ settler: Settler, _ outcome: Settler.Outcome, at now: Date) {
        guard case .stillChanging = outcome else { return }
        carryOver(settler.moving, at: now)
    }

    /// The same for a wait.
    public mutating func settled(_ waiter: AdaptiveWaiter, _ outcome: AdaptiveWaiter.Outcome, at now: Date) {
        guard case .stillChanging = outcome else { return }
        carryOver(waiter.moving, at: now)
    }

    private mutating func carryOver(_ moving: Set<Int>, at now: Date) {
        guard !moving.isEmpty else { return }
        for _ in 0..<Settler.animatedAfter { record(moving, at: now) }
    }

    public mutating func clear() { (frames, frozenAt) = ([], nil) }
}
