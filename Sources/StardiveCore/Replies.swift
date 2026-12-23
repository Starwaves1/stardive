import CoreGraphics
import Foundation

/// A reply on screen, in global screen points (top-left origin).
public struct Bubble: Codable, Sendable, Equatable {
    public enum Placement: Codable, Sendable, Equatable {
        /// Beside the mouse pointer when it is shown.
        case pointer
        /// Beside this point, offset so it never covers it.
        case near(CGPoint)
        /// Top-left corner here.
        case at(CGPoint)
    }

    public struct Style: Codable, Sendable, Equatable {
        public var size: Double
        public var color: RGBA
        public var background: RGBA?
        /// Outline color; nil draws a faint one that contrasts with the background.
        public var border: RGBA?

        /// Stardive's own replies, before the theme decides their colors.
        public var isPlain: Bool { color == .white && background == .bubble && border == nil }

        public init(size: Double = 15, color: RGBA = .white, background: RGBA? = .bubble) {
            self.size = size
            self.color = color
            self.background = background
        }
    }

    public var text: String
    public var placement: Placement
    public var tail: CGPoint?
    public var style: Style

    public init(_ text: String, placement: Placement = .pointer, tail: CGPoint? = nil, style: Style = Style()) {
        self.text = text
        self.placement = placement
        self.tail = tail
        self.style = style
    }
}

/// Stardive's newest reply. A newer one replaces it.
public struct Replies: Sendable, Equatable {
    public enum Stay: Sendable, Equatable {
        case until(Date)
    }

    public struct Reply: Sendable, Equatable {
        public let bubble: Bubble
        public let stay: Stay
        /// What Claude said, before `Glance.trim`.
        public let source: String
        /// Stardive's own notice: it outlives the session that caused it.
        public var isNotice = false

        public var until: Date? {
            if case .until(let date) = stay { date } else { nil }
        }
    }

    /// Every reply goes after this long, or sooner at Claude's next action or when the user speaks.
    public static let lifetime: TimeInterval = 10
    /// Claude's next action leaves the current reply this long, so a line said just before it can still be read.
    public static let afterAction: TimeInterval = 1.5

    public static let windowTitle = "Stardive Replies"
    public static let listeningTitle = "Stardive Listening"
    public static let cursorTitle = "Stardive Cursor"

    public private(set) var current: Reply?
    /// Owed to Claude with the next message: its last reply ran long.
    public private(set) var pendingNote: String?
    public var settings = ReplySettings()
    /// The full text of the newest reply, for the menu.
    public private(set) var last: String?

    public init() {}

    public var nextExpiry: Date? { current?.until }

    public static func readingTime(_ text: String) -> TimeInterval {
        let words = text.split(whereSeparator: \.isWhitespace).count
        return max(5, 0.25 * Double(words))
    }

    /// What the user sees asks them something, so it waits for their answer.
    public static func holds(_ shown: String) -> Bool {
        shown.contains("?")
    }

    /// Shows all of `bubble` (its window sizes to the text), with `.pointer` pinned to where the pointer is now, for
    /// `lifetime`.
    @discardableResult
    public mutating func say(_ bubble: Bubble, pointer: CGPoint, at now: Date) -> Int? {
        var shown = bubble
        if shown.placement == .pointer { shown.placement = .near(pointer) }
        shown.text = bubble.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if shown.style == Bubble.Style() { shown.style.size = settings.size }
        current = Reply(bubble: shown, stay: .until(now + Self.lifetime * settings.timeScale), source: bubble.text)
        last = bubble.text
        return nil
    }

    /// Claude acts again: the reply on screen goes shortly.
    public mutating func actionStarted(at now: Date) {
        guard let current, let until = current.until, until > now + Self.afterAction else { return }
        self.current = Reply(bubble: current.bubble, stay: .until(now + Self.afterAction), source: current.source)
    }

    /// Stardive's own error or notice by the pointer: shown for its reading time, then gone. Never held, even when it
    /// ends in a question mark.
    public mutating func notice(_ text: String, pointer: CGPoint, at now: Date) {
        say(Bubble(text), pointer: pointer, at: now)
        guard let shown = current else { return }
        current = Reply(bubble: shown.bubble, stay: .until(now + Self.readingTime(shown.bubble.text) * settings.timeScale), source: text,
                        isNotice: true)
    }

    /// Claude can't be reached: stays put until Claude acts, the turn ends or the user closes it. `outageLifetime` outlasts
    /// claude's longest wait between tries.
    public mutating func unreachable(_ text: String, pointer: CGPoint, at now: Date) {
        if current?.source != text { say(Bubble(text), pointer: pointer, at: now) }
        guard let shown = current else { return }
        current = Reply(bubble: shown.bubble, stay: .until(now + Self.outageLifetime), source: text, isNotice: true)
    }

    public static let outageLifetime: TimeInterval = 120

    /// The task's final answer stays for `lifetime`, or until the user speaks. When it repeats what is on screen,
    /// the bubble keeps its place.
    @discardableResult
    public mutating func finish(_ result: String, pointer: CGPoint, at now: Date) -> Int? {
        guard !result.isEmpty else { return nil }
        var words: Int?
        if current?.source != result { words = say(Bubble(result), pointer: pointer, at: now) }
        guard let current else { return words }
        self.current = Reply(bubble: current.bubble, stay: .until(now + Self.lifetime * settings.timeScale), source: current.source)
        return words
    }

    public mutating func takeNote() -> String? {
        defer { pendingNote = nil }
        return pendingNote
    }

    /// The user spoke, which answers a question and dismisses a final reply.
    public mutating func userAnswered() {
        current = nil
    }

    /// The session that asked is gone, so nothing can answer its question.
    public mutating func sessionEnded() {
        if let current, !current.isNotice, Self.holds(current.bubble.text) { self.current = nil }
    }

    public mutating func expire(at now: Date) {
        if let until = current?.until, until <= now { current = nil }
    }

    public mutating func clear() {
        current = nil
    }

    /// Screenshots for Claude leave out the reply, listening and cursor windows that this Stardive app owns.
    public static func isHiddenFromClaude(title: String?, ownerPID: Int32?, stardivePID: Int32?) -> Bool {
        [windowTitle, listeningTitle, cursorTitle].contains(title) && ownerPID != nil && ownerPID == stardivePID
    }
}

/// How replies look and last, from Settings.
public struct ReplySettings: Sendable, Equatable {
    public var size: Double = 15
    public var timeScale: Double = 1
    public var maxWords = 12

    public init(size: Double = 15, timeScale: Double = 1, maxWords: Int = 12) {
        (self.size, self.timeScale, self.maxWords) = (size, timeScale, maxWords)
    }
}

/// A reply is a glance, not a report.
public enum Glance {
    public static let maxWords = 12
    public static let maxCharacters = 80

    /// About 6.7 characters per word, as 80 is to 12.
    static func characters(for words: Int) -> Int { max(40, words * 20 / 3) }

    public static func words(_ text: String) -> Int {
        text.split(whereSeparator: \.isWhitespace).count
    }

    public static func isTooLong(_ text: String, maxWords: Int = maxWords) -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return words(text) > maxWords || text.count > characters(for: maxWords)
    }

    /// A long reply becomes its last question, or else its first sentence, cut to the cap.
    public static func trim(_ text: String, maxWords: Int = maxWords) -> String {
        let maxCharacters = characters(for: maxWords)
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isTooLong(text, maxWords: maxWords) else { return text }
        let sentences = text.replacing(/([.!?])\s+/) { "\($0.output.1)\u{1E}" }.split(separator: "\u{1E}").map(String.init)
        let pick = sentences.last { $0.hasSuffix("?") } ?? sentences.first ?? text
        guard isTooLong(pick, maxWords: maxWords) else { return pick }
        var kept: [Substring] = []
        for word in pick.split(whereSeparator: \.isWhitespace) {
            guard kept.count < maxWords, (kept + [word]).joined(separator: " ").count < maxCharacters else { break }
            kept.append(word)
        }
        var short = kept.isEmpty ? String(pick.prefix(maxCharacters - 1)) : kept.joined(separator: " ")
        while let last = short.last, ",;:-–—".contains(last) { short.removeLast() }
        return short + (pick.hasSuffix("?") ? "…?" : "…")
    }

    public static func note(words: Int) -> String {
        "(Stardive: your last reply was \(words) words; keep replies ≤8 words.)"
    }
}

/// Where a bubble of a given size goes: beside its anchor without covering it, flipped to stay on that anchor's display.
public enum BubbleLayout {
    /// Below-right of the anchor clears the arrow cursor's body, whose hotspot is its top-left tip.
    public static let offset = CGSize(width: 16, height: 22)
    public static let flippedGap: CGFloat = 10
    public static let margin: CGFloat = 8
    /// Between a reply and the approval prompt it steps around.
    public static let avoidGap: CGFloat = 10

    public static func frame(_ size: CGSize, placement: Bubble.Placement, pointer: CGPoint, screens: [CGRect]) -> CGRect {
        switch placement {
        case .at(let corner):
            return keepOn(screen(for: corner, screens), CGRect(origin: corner, size: size))
        case .near(let anchor):
            return beside(anchor, size, screen(for: anchor, screens))
        case .pointer:
            return beside(pointer, size, screen(for: pointer, screens))
        }
    }

    static func beside(_ p: CGPoint, _ size: CGSize, _ screen: CGRect) -> CGRect {
        var box = CGRect(origin: CGPoint(x: p.x + offset.width, y: p.y + offset.height), size: size)
        if box.maxX > screen.maxX - margin { box.origin.x = p.x - flippedGap - size.width }
        if box.maxY > screen.maxY - margin { box.origin.y = p.y - flippedGap - size.height }
        return keepOn(screen, box)
    }

    /// `box` moved off `avoidRect`: just above or below it, whichever is nearer and fits on the display, or beside it when
    /// `box` is too tall for either.
    static func clear(_ box: CGRect, of avoidRect: CGRect, screens: [CGRect]) -> CGRect {
        guard box.intersects(avoidRect.insetBy(dx: -avoidGap, dy: -avoidGap)) else { return box }
        let room = screen(for: box.origin, screens).insetBy(dx: margin, dy: margin)
        let above = avoidRect.minY - avoidGap - box.height
        let below = avoidRect.maxY + avoidGap
        let rows = [above, below].filter { $0 >= room.minY && $0 + box.height <= room.maxY }
        if let y = rows.min(by: { abs($0 - box.minY) < abs($1 - box.minY) }) {
            return CGRect(origin: CGPoint(x: box.minX, y: y), size: box.size)
        }
        let columns = [avoidRect.maxX + avoidGap, avoidRect.minX - avoidGap - box.width]
        guard let x = columns.first(where: { $0 >= room.minX && $0 + box.width <= room.maxX }) else { return box }
        return CGRect(origin: CGPoint(x: x, y: box.minY), size: box.size)
    }

    static func keepOn(_ screen: CGRect, _ box: CGRect) -> CGRect {
        var box = box
        box.origin.x = max(screen.minX + margin, min(box.minX, screen.maxX - margin - box.width))
        box.origin.y = max(screen.minY + margin, min(box.minY, screen.maxY - margin - box.height))
        return box
    }

    /// The display holding `p`, or the nearest one.
    static func screen(for p: CGPoint, _ screens: [CGRect]) -> CGRect {
        if let hit = screens.first(where: { $0.contains(p) }) { return hit }
        func distance(_ r: CGRect) -> CGFloat {
            hypot(max(r.minX - p.x, 0, p.x - r.maxX), max(r.minY - p.y, 0, p.y - r.maxY))
        }
        return screens.min { distance($0) < distance($1) } ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
    }
}

/// Where Claude last acted (its pointer's last point), kept briefly after its pointer hides so the reply that ends a task
/// still lands on Claude's display.
public struct AgentAnchor: Sendable, Equatable {
    /// How long the point outlives its pointer: the final reply follows the hide within the same moment.
    public static let grace: TimeInterval = 2

    private var last: CGPoint?
    private var hiddenAt: TimeInterval?

    public init() {}

    public mutating func moved(to point: CGPoint) {
        (last, hiddenAt) = (point, nil)
    }

    /// Claude's pointer hid: its task ended or stopped. `now` is seconds on one clock.
    public mutating func hidden(at now: TimeInterval) {
        if last != nil, hiddenAt == nil { hiddenAt = now }
    }

    public func point(at now: TimeInterval) -> CGPoint? {
        guard let hiddenAt else { return last }
        return now - hiddenAt <= Self.grace ? last : nil
    }
}

/// Replies go where the user will read them without covering the user's work: beside the user's pointer, unless Claude is working on
/// another display, where they go beside Claude's last action instead.
public enum ReplyAnchor {
    /// `bubble` with a pointer placement (`.pointer`, or `.near` the user's pointer as `Replies.say` pins it, which carries no
    /// tail) moved beside `agent` when that lies on a different display than the user's pointer. Other placements are Claude's
    /// own choice and stay.
    public static func place(_ bubble: Bubble, pointer: CGPoint, agent: CGPoint?, screens: [CGRect]) -> Bubble {
        guard let agent else { return bubble }
        let theirs: CGPoint
        switch bubble.placement {
        case .pointer: theirs = pointer
        case .near(let pinned) where bubble.tail == nil: theirs = pinned
        default: return bubble
        }
        guard let claudes = screens.first(where: { $0.contains(agent) }),
              screens.first(where: { $0.contains(theirs) }) != claudes
        else { return bubble }
        var moved = bubble
        moved.placement = .near(agent)
        return moved
    }

    /// `bubble` pinned clear of `avoidRect` (the approval prompt on screen) when it would cover it.
    public static func clear(_ bubble: Bubble, of avoidRect: CGRect?, pointer: CGPoint, screens: [CGRect]) -> Bubble {
        guard let avoidRect else { return bubble }
        let (box, _) = OverlayRenderer.layout(bubble, pointer: pointer, screens: screens)
        let clear = BubbleLayout.clear(box, of: avoidRect, screens: screens)
        guard clear != box else { return bubble }
        var moved = bubble
        moved.placement = .at(clear.origin)
        return moved
    }
}
