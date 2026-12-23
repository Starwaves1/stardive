import CoreGraphics
import Foundation

public struct RGBA: Codable, Sendable, Equatable {
    public var r, g, b, a: Double

    public init(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1) {
        (self.r, self.g, self.b, self.a) = (r, g, b, a)
    }

    public static let red = RGBA(1, 0.17, 0.17)
    public static let white = RGBA(1, 1, 1)
    public static let backing = RGBA(1, 1, 1, 0.88)
    public static let bubble = RGBA(0.08, 0.08, 0.1, 0.86)

    static let named: [String: RGBA] = [
        "red": .red, "green": RGBA(0.1, 0.8, 0.25), "blue": RGBA(0.1, 0.45, 1), "yellow": RGBA(1, 0.85, 0),
        "orange": RGBA(1, 0.55, 0), "purple": RGBA(0.65, 0.3, 1), "pink": RGBA(1, 0.3, 0.7),
        "white": .white, "black": RGBA(0, 0, 0), "gray": RGBA(0.5, 0.5, 0.5),
    ]

    /// A color name from `named`, or "#rrggbb" / "#rrggbbaa".
    public static func parse(_ text: String) -> RGBA? {
        let text = text.trimmingCharacters(in: .whitespaces).lowercased()
        if let color = named[text] { return color }
        guard text.hasPrefix("#"), [7, 9].contains(text.count), let v = UInt32(text.dropFirst(), radix: 16) else { return nil }
        let bytes = text.count == 7 ? [v >> 16, v >> 8, v, 255] : [v >> 24, v >> 16, v >> 8, v]
        let c = bytes.map { Double($0 & 0xFF) / 255 }
        return RGBA(c[0], c[1], c[2], c[3])
    }

    public func with(alpha: Double) -> RGBA { RGBA(r, g, b, alpha) }

    public var isDark: Bool { 0.2126 * r + 0.7152 * g + 0.0722 * b < 0.5 }

    public var cgColor: CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: a) }
}

/// One annotation in global screen points (top-left origin, like CGEvent).
public struct Drawing: Codable, Sendable, Equatable {
    public enum Shape: Codable, Sendable, Equatable {
        case rect(CGRect)
        case ellipse(CGRect)
        case line(from: CGPoint, to: CGPoint)
        case arrow(from: CGPoint, to: CGPoint)
        case text(String, at: CGPoint, size: Double, background: RGBA?, tail: CGPoint? = nil)
    }

    public var shape: Shape
    public var color: RGBA
    public var lineWidth: Double
    public var fill: RGBA?

    public init(_ shape: Shape, color: RGBA = .red, lineWidth: Double = 4, fill: RGBA? = nil) {
        self.shape = shape
        self.color = color
        self.lineWidth = lineWidth
        self.fill = fill
    }
}

/// What Claude's own pointer does on arriving at a point.
public enum CursorAction: String, Codable, Sendable, Equatable {
    case move, click, doubleClick, rightClick, scrollUp, scrollDown, scrollLeft, scrollRight, dragStart, dragEnd

    public static func click(_ button: MouseButton, count: Int) -> CursorAction {
        button == .right ? .rightClick : count > 1 ? .doubleClick : .click
    }

    /// `dx`, `dy` as the scroll tool counts them: positive is left and up.
    public static func scroll(dx: Int, dy: Int) -> CursorAction {
        dy != 0 ? (dy > 0 ? .scrollUp : .scrollDown) : (dx > 0 ? .scrollLeft : .scrollRight)
    }
}

public enum OverlayRequest: Codable, Sendable, Equatable {
    case draw(Drawing)
    case clear
    case say(Bubble)
    /// Asks whether Stardive's input actions must wait (the user's voice capture holds focus).
    case inputGate
    /// Asks whether the user named this host aloud during the current task.
    case saidHost(String)
    /// A step a script took through `stardive act`, for the chat history.
    case step(String)
    /// Claude asks the user for one of the user's claude.ai connectors.
    case requestConnector(name: String, reason: String)
    /// Claude asks to run a full Claude Code agent on a subtask; the reply carries its result.
    case requestClaudeCode(task: String, reason: String, cwd: String?)
    /// Claude hangs up the hands-free call because the user said the user's done.
    case endCall(reason: String)
    /// Claude's own pointer glides to a global top-left point, then does `action`.
    case cursorMove(x: Double, y: Double, action: CursorAction?)
    case cursorHide

    /// Requests that ask the user for something or end the user's call: only Stardive's own MCP process may send these, never a
    /// script or `stardive act`.
    public var isPrivileged: Bool {
        switch self {
        case .requestConnector, .requestClaudeCode, .endCall: true
        default: false
        }
    }
}

/// What the app answers for requests that aren't drawings.
public struct OverlayHooks {
    public var say: (Bubble) -> Void
    public var inputPaused: () -> Bool
    public var saidHost: (String) -> Bool
    /// A task's session is running. Drawings and replies arriving without one (say, just after Stop) are dropped.
    public var isLive: () -> Bool
    public var step: (String) -> Void
    /// The sender is Stardive's own MCP process for the running session.
    public var trusted = true
    /// Why input must not happen at all right now (a request is waiting for the user's answer), or nil.
    public var holdReason: () -> String? = { nil }
    /// Returns an error message, or nil once the request is on screen.
    public var requestConnector: (String, String) -> String? = { _, _ in "connectors aren't available here" }
    /// Returns an error message, or nil once the call is ending.
    public var endCall: (String) -> String? = { _ in "No call is active." }
    public var cursorMove: (CGPoint, CursorAction?) -> Void = { _, _ in }
    public var cursorHide: () -> Void = {}

    public init(say: @escaping (Bubble) -> Void, inputPaused: @escaping () -> Bool, saidHost: @escaping (String) -> Bool,
                isLive: @escaping () -> Bool, step: @escaping (String) -> Void = { _ in }) {
        (self.say, self.inputPaused, self.saidHost, self.isLive, self.step) = (say, inputPaused, saidHost, isLive, step)
    }
}

public struct OverlayReply: Codable, Sendable, Equatable {
    public var id: String?
    public var cleared: Int?
    public var said: Bool?
    public var paused: Bool?
    public var heard: Bool?
    public var text: String?
    public var error: String?

    public init(id: String? = nil, cleared: Int? = nil, said: Bool? = nil, paused: Bool? = nil, heard: Bool? = nil,
                text: String? = nil, error: String? = nil) {
        self.heard = heard
        self.text = text
        self.id = id
        self.cleared = cleared
        self.said = said
        self.paused = paused
        self.error = error
    }
}

/// What is on screen right now, in drawing order.
public struct DrawingBoard: Sendable {
    public private(set) var items: [(id: String, drawing: Drawing)] = []
    private var nextID = 1

    public init() {}

    public var drawings: [Drawing] { items.map(\.drawing) }

    /// Drawings change the board; everything else is the app's to answer, since it lives with the task.
    public mutating func apply(_ request: OverlayRequest, _ hooks: OverlayHooks) -> OverlayReply {
        if request.isPrivileged, !hooks.trusted { return OverlayReply(error: "Only Stardive's own tools can ask for that.") }
        switch request {
        case .draw, .clear, .say, .step, .requestConnector, .endCall, .cursorMove:
            guard hooks.isLive() else { return OverlayReply(error: "No Stardive task is running.") }
        case .inputGate, .saidHost, .cursorHide:
            break
        case .requestClaudeCode:
            return OverlayReply(error: "Claude Code subtasks need the Stardive app")
        }
        switch request {
        case .inputGate:
            let reason = hooks.holdReason()
            return OverlayReply(paused: hooks.inputPaused() || reason != nil, text: reason)
        case .saidHost(let host):
            return OverlayReply(heard: hooks.saidHost(host))
        case .say(let bubble):
            hooks.say(bubble)
            return OverlayReply(said: true)
        case .step(let summary):
            hooks.step(summary)
            return OverlayReply()
        case .requestConnector(let name, let reason):
            if let error = hooks.requestConnector(name, reason) { return OverlayReply(error: error) }
            return OverlayReply(said: true)
        case .requestClaudeCode:
            return OverlayReply(error: "Claude Code subtasks need the Stardive app")
        case .endCall(let reason):
            if let error = hooks.endCall(reason) { return OverlayReply(error: error) }
            return OverlayReply(said: true)
        case .cursorMove(let x, let y, let action):
            hooks.cursorMove(CGPoint(x: x, y: y), action)
            return OverlayReply()
        case .cursorHide:
            hooks.cursorHide()
            return OverlayReply()
        case .draw(let drawing):
            let id = "d\(nextID)"
            nextID += 1
            items.append((id, drawing))
            return OverlayReply(id: id)
        case .clear:
            defer { items.removeAll() }
            return OverlayReply(cleared: items.count)
        }
    }
}
