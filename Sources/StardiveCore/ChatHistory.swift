import Foundation

/// This app run's back-and-forth, for the panel. Kept in memory only, never written anywhere.
public struct ChatHistory: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case user(String)
        /// One Stardive turn: everything it said in full, and the steps it took.
        case stardive(text: String, steps: [String])
        /// A fresh claude session started.
        case newConversation
    }

    public struct Entry: Sendable, Equatable, Identifiable {
        public let id: Int
        public var kind: Kind
        public let at: Date
        /// A dim line under a Stardive turn: what it would have cost at API prices.
        public var note: String?
    }

    public static let limit = 400

    public private(set) var entries: [Entry] = []
    private var nextID = 0

    public init() {}

    public var isEmpty: Bool { entries.isEmpty }

    public mutating func userSaid(_ text: String, at now: Date) {
        append(.user(text), at: now)
    }

    /// Text Stardive said, in full. Repeating the turn's last paragraph (claude's final result usually does) adds nothing.
    public mutating func stardiveSaid(_ text: String, at now: Date) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        updateTurn(at: now) { said, _ in
            guard said.components(separatedBy: "\n\n").last != text else { return }
            said = said.isEmpty ? text : said + "\n\n" + text
        }
    }

    /// A step under the current Stardive turn; a run of the same step collapses to "clicked ×40".
    public mutating func step(_ summary: String, at now: Date) {
        updateTurn(at: now) { _, steps in
            guard let last = steps.last else { return steps.append(summary) }
            let (base, count) = Self.repeats(last)
            if base == summary { steps[steps.count - 1] = "\(summary) ×\(count + 1)" } else { steps.append(summary) }
        }
    }

    static func repeats(_ step: String) -> (String, Int) {
        guard let match = step.wholeMatch(of: /(.*) ×(\d+)/), let n = Int(match.output.2) else { return (step, 1) }
        return (String(match.output.1), n)
    }

    /// Notes the current Stardive turn's cost.
    public mutating func cost(_ line: String) {
        guard let last = entries.indices.last, case .stardive = entries[last].kind else { return }
        entries[last].note = line
    }

    public mutating func newConversation(at now: Date) {
        guard let last = entries.last, last.kind != .newConversation else { return }
        append(.newConversation, at: now)
    }

    public mutating func clear() {
        entries.removeAll()
    }

    private mutating func updateTurn(at now: Date, _ change: (inout String, inout [String]) -> Void) {
        if let last = entries.indices.last, case .stardive(var text, var steps) = entries[last].kind {
            change(&text, &steps)
            entries[last].kind = .stardive(text: text, steps: steps)
        } else {
            var (text, steps) = ("", [String]())
            change(&text, &steps)
            append(.stardive(text: text, steps: steps), at: now)
        }
    }

    private mutating func append(_ kind: Kind, at now: Date) {
        entries.append(Entry(id: nextID, kind: kind, at: now, note: nil))
        nextID += 1
        if entries.count > Self.limit { entries.removeFirst(entries.count - Self.limit) }
    }
}

/// A tool call as a short, dim line in the panel. Typed text is counted, never shown.
public enum StepSummary {
    public static func describe(_ tool: String, _ input: [String: JSONValue]) -> String? {
        if let call = connector(tool, input) { return call }
        let name = tool.replacingOccurrences(of: "mcp__stardive__", with: "")
        switch name {
        case "click": return (input["count"]?.int ?? 1) > 1 ? "double-clicked" : "clicked"
        case "type": return "typed \(input["text"]?.string?.count ?? 0) chars"
        case "key": return "pressed \(input["combo"]?.string ?? "a key")"
        case "scroll": return "scrolled \(input["direction"]?.string ?? "")"
        case "drag": return "dragged"
        case "open_app": return "opened \(input["name"]?.string ?? "an app")"
        case "open_url": return "opened \(input["url"]?.string.flatMap { URL(string: $0)?.host() } ?? "a link")"
        case "wait": return "waited"
        case "screenshot": return "looked"
        case "displays": return "listed displays"
        case "windows": return "listed windows"
        case "move_window": return "moved \(input["app"]?.string ?? "a window") to \(input["display"]?.string ?? "another display")"
        case "set_fullscreen": return "\(input["on"] == .bool(true) ? "full screen" : "left full screen") \(input["app"]?.string ?? "")"
        case "draw_shape": return "drew \(input["kind"]?.string ?? "a shape")"
        case "draw_text": return "labelled"
        case "clear_drawings": return "cleared drawings"
        case "Bash":
            let command = (input["command"]?.string ?? "").split(whereSeparator: \.isNewline).joined(separator: " ")
            return "ran " + (command.count > 60 ? String(command.prefix(59)) + "…" : command)
        case "WebSearch":
            let query = input["query"]?.string ?? ""
            return "searched the web for '\(query.count > 40 ? String(query.prefix(39)) + "…" : query)'"
        case "request_connector": return "asked for \(input["name"]?.string ?? "a connector")"
        case "say", "memory_list", "memory_read", "memory_search": return nil
        case "memory_write", "memory_append": return "remembered \(input["path"]?.string ?? "")"
        case "memory_delete": return "forgot \(input["path"]?.string ?? "")"
        case "memory_move": return "moved memory \(input["from"]?.string ?? "") → \(input["to"]?.string ?? "")"
        default: return name
        }
    }
}
