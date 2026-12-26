import Foundation

/// Something the user's Claude Code can connect to: a claude.ai connector (Notion, Gmail, …), a plugin's MCP server
/// (playwright, browser-use, …) or one of the user's own MCP servers. Stardive never sees their credentials: claude loads them
/// itself, and Stardive hides the ones not granted with `--disallowedTools`. (claude.ai connectors can't be named in
/// `--mcp-config`, whose `claudeai-proxy` type is reserved, and load only without `--strict-mcp-config`.)
public struct Connector: Codable, Sendable, Hashable {
    public enum Kind: String, Codable, Sendable {
        case claudeAI, plugin, server, claudeCode
    }

    /// As claude lists it: "Google Drive", "playwright".
    public var name: String
    public var kind: Kind
    /// The plugin a plugin server belongs to.
    public var plugin: String?
    /// Connected when last checked; failing or unapproved servers are listed but can't be used.
    public var available: Bool

    public init(name: String, kind: Kind = .claudeAI, plugin: String? = nil, available: Bool = true) {
        (self.name, self.kind, self.plugin, self.available) = (name, kind, plugin, available)
    }

    /// Not a connector: permission to run a full Claude Code agent for a subtask, granted the same way.
    public static let claudeCode = Connector(name: "Claude Code", kind: .claudeCode)

    /// The MCP server id in tool names: "claude_ai_Google_Drive", "plugin_playwright_playwright"; "claude_code".
    public var id: String {
        let safe = { (s: String) in s.replacingOccurrences(of: " ", with: "_") }
        return switch kind {
        case .claudeCode: "claude_code"
        case .claudeAI: "claude_ai_" + safe(name)
        case .plugin: "plugin_\(safe(plugin ?? ""))_\(safe(name))"
        case .server: safe(name)
        }
    }

    public var toolPrefix: String { "mcp__" + id }

    /// claude.ai connectors can only be loaded by claude itself (no --strict-mcp-config); the rest Stardive declares.
    public var isClaudeAI: Bool { kind == .claudeAI }

    public static func == (a: Connector, b: Connector) -> Bool { a.id == b.id }
    public func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

public enum ConnectorDiscovery {
    public struct Found: Sendable, Equatable {
        public var connectors: [Connector]
        /// Discovery itself failed (claude missing, no output); the catalog says so.
        public var failed: Bool
        /// When claude listed them, which may be long before they were read from the cache.
        public var listed: Date?

        public init(connectors: [Connector], failed: Bool, listed: Date? = nil) {
            (self.connectors, self.failed, self.listed) = (connectors, failed, listed)
        }
    }

    /// Everything in `claude mcp list` output, one "<label>: <target> - <status>" line each.
    public static func parse(_ list: String) -> [Connector] {
        list.split(separator: "\n").compactMap { raw in
            let line = String(raw)
            guard let colon = line.range(of: ": "), let dash = line.range(of: " - ", options: .backwards) else { return nil }
            let label = String(line[..<colon.lowerBound])
            let available = line[dash.upperBound...].contains("✔")
            if label.hasPrefix("claude.ai ") {
                return Connector(name: String(label.dropFirst(10)), kind: .claudeAI, available: available)
            }
            if label.hasPrefix("plugin:") {
                let parts = label.split(separator: ":").map(String.init)
                guard parts.count == 3 else { return nil }
                return Connector(name: parts[2], kind: .plugin, plugin: parts[1], available: available)
            }
            return label.isEmpty || label.contains(" ") ? nil : Connector(name: label, kind: .server, available: available)
        }
    }

    /// `claude mcp list` checks every server's health, so one that hangs would hang it too.
    public static let listTimeout: TimeInterval = 20

    /// `claude mcp list`, run the way Stardive runs claude. Only names and status are kept; nothing is logged.
    public static func claudeList() throws -> String {
        guard let claude = ClaudeCommand.locateClaude() else { throw SessionFactory.Failure.claudeNotFound }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: claude)
        process.arguments = ["mcp", "list"]
        process.environment = ClaudeCommand.environment(from: ProcessInfo.processInfo.environment)
        let workdir = SessionFactory.workingDirectory
        try FileManager.default.createDirectory(at: workdir, withIntermediateDirectories: true)
        process.currentDirectoryURL = workdir
        return try output(of: process, within: listTimeout)
    }

    /// What `process` prints until it exits. Past `limit` it is killed with everything it started, and this throws.
    static func output(of process: Process, within limit: TimeInterval) throws -> String {
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        let deadline = DispatchTime.now() + limit
        try process.run()
        guard let data = readToEnd(out.fileHandleForReading, by: deadline), exited.wait(timeout: deadline) == .success else {
            if process.isRunning {
                let pid = process.processIdentifier
                for child in Set(ProcessTree.descendants(of: pid) + ProcessTree.group(pid) + [pid]) { kill(child, SIGKILL) }
            }
            throw DesktopError("\(process.executableURL?.lastPathComponent ?? "the command") took longer than \(limit) s")
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// Nil when the other end is still open at `deadline`. A plain read would wait for as long as any child holds it.
    private static func readToEnd(_ file: FileHandle, by deadline: DispatchTime) -> Data? {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16384)
        while true {
            let now = DispatchTime.now()
            guard now < deadline else { return nil }
            var waiting = pollfd(fd: file.fileDescriptor, events: Int16(POLLIN), revents: 0)
            let left = (deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000 + 1
            guard poll(&waiting, 1, Int32(clamping: left)) > 0 else { continue }
            let count = read(file.fileDescriptor, &buffer, buffer.count)
            guard count > 0 else { return data }
            data.append(contentsOf: buffer[..<count])
        }
    }

    public static func find(_ text: String, in connectors: [Connector]) -> Connector? {
        let key = text.lowercased().replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "claude ai ", with: "")
            .replacingOccurrences(of: " (plugin)", with: "")
        let all = connectors + [.claudeCode]
        return all.first { $0.name.lowercased() == key || $0.id.lowercased() == text.lowercased() }
            ?? all.first { $0.name.lowercased().contains(key) || key.contains($0.name.lowercased()) }
    }

    /// The list, cached (names and status only) for an hour in `cache`.
    public static func load(cache: URL = StardiveLog.directory.appending(path: "connectors-v2.json"), maxAge: TimeInterval = ConnectorRefresh.maxAge,
                            now: Date = Date(), list: () throws -> String) -> Found {
        struct Cached: Codable { var at: Date; var connectors: [Connector] }
        if let data = try? Data(contentsOf: cache), let cached = try? JSONDecoder().decode(Cached.self, from: data),
           now.timeIntervalSince(cached.at) < maxAge {
            return Found(connectors: cached.connectors, failed: false, listed: cached.at)
        }
        guard let text = try? list() else { return Found(connectors: [], failed: true) }
        let fresh = parse(text)
        guard !fresh.isEmpty || text.contains("No MCP servers") else { return Found(connectors: [], failed: true) }
        if let data = try? JSONEncoder().encode(Cached(at: now, connectors: fresh)) { try? data.write(to: cache, options: .atomic) }
        return Found(connectors: fresh, failed: false, listed: now)
    }
}

/// When to list the connectors again. Nothing runs on a timer: each moment that needs the list (launch, a hold, a call, a task,
/// Settings) asks, and claude runs only if the list is old and no run is under way.
public struct ConnectorRefresh: Sendable {
    public static let maxAge: TimeInterval = 3600
    /// After a failure, so holds in a row don't each run a claude that can't answer.
    public static let retryDelay: TimeInterval = 60

    private var running = false
    private var due = Date.distantPast

    public init() {}

    /// Whether to list them now; if so, `finish` must follow.
    public mutating func begin(at now: Date) -> Bool {
        guard !running, now >= due else { return false }
        running = true
        return true
    }

    public mutating func finish(_ found: ConnectorDiscovery.Found, at now: Date) {
        running = false
        due = found.failed ? now + Self.retryDelay : (found.listed ?? now) + Self.maxAge
    }
}

/// What every session is told exists: ~1 line per connector, capped near 1k tokens.
public enum ConnectorCatalog {
    public static let limit = 4000

    static let known: [String: String] = [
        "notion": "notes, docs and databases: search, read, write pages",
        "gmail": "read, search, draft and send the user's email",
        "google calendar": "the user's calendar: list, create and move events",
        "google drive": "find and read the user's Drive files and docs",
        "spotify": "search music, playlists, the user's library",
        "mapbox": "maps, places, directions and travel times",
        "consensus": "search scientific papers",
        "wispr flow": "the user's meeting notes and transcripts",
        "claude docs": "the user's Claude Docs documents",
        "playwright": "drive a headless browser: open pages, click, fill forms",
        "browser-use": "automate a browser, including the user's logged-in Chrome",
        "ardia": "the user's main browser: read and use its tabs and logins",
        "discord": "Discord messages and channels",
        "imessage": "iMessage chats",
        "claude code": "full agent: the user's files, code, shell, web search, CLAUDE.md",
    ]

    /// A ≤10-word "good for" line: a known description, else what its tool names do.
    public static func goodFor(_ connector: Connector, tools: [String]) -> String {
        if let line = known[connector.name.lowercased()] { return line }
        let prefix = connector.toolPrefix + "__"
        let stem = connector.name.lowercased() + "-"
        var phrases: [String] = []
        for tool in tools where tool.hasPrefix(prefix) {
            var verb = String(tool.dropFirst(prefix.count)).lowercased()
            if verb.hasPrefix(stem) { verb.removeFirst(stem.count) }
            let phrase = verb.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ")
            if !phrases.contains(phrase) { phrases.append(phrase) }
        }
        guard !phrases.isEmpty else { return connector.kind == .plugin ? "tools from the \(connector.plugin ?? "") plugin" : "MCP tools" }
        var words: [String] = []
        for phrase in phrases {
            let next = phrase.split(separator: " ").map(String.init)
            guard words.count + next.count <= 10 else { break }
            words += next
            words[words.count - 1] += ","
        }
        if words.isEmpty { words = Array(phrases[0].split(separator: " ").map(String.init).prefix(10)) }
        return words.joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: ","))
    }

    /// `unloadable`: ids of plugin or own servers whose definition Stardive couldn't find.
    public static func text(_ found: ConnectorDiscovery.Found, always: [String], tools: [String], unloadable: Set<String> = []) -> String {
        if found.failed {
            return "(Couldn't list the user's connectors right now. You can still request one by name, or Claude Code.)\n"
        }
        var out = ""
        for connector in found.connectors + [.claudeCode] {
            let kind = switch connector.kind {
            case .claudeAI: "claude.ai"
            case .plugin: "plugin"
            case .server: "the user's MCP server"
            case .claudeCode: "agent"
            }
            let status = !connector.available ? "unavailable (failing)"
                : unloadable.contains(connector.id) ? "can't load in Stardive"
                : always.contains(connector.id) ? "granted always" : "available"
            let line = "- \(connector.name) (\(kind)) — \(status) — \(goodFor(connector, tools: tools))\n"
            guard out.count + line.count <= limit - 40 else {
                out += "- … more; ask for one by name\n"
                break
            }
            out += line
        }
        return out
    }
}

public enum ConnectorScope: String, Sendable, Equatable {
    /// Only for the task in progress.
    case once
    case session, always, no
}

/// Who may use what: always (from Settings), this session (until the claude session's task ends for good), once (until
/// the current task finishes).
/// Once: this task only. This session: until Stardive quits, the call ends, or `sessionIdleLimit` with no activity.
/// Always lives in settings.
public struct Grants: Sendable, Equatable {
    public private(set) var session = Set<String>()
    public private(set) var once = Set<String>()
    private var lastActive: Date?

    public static let sessionIdleLimit: TimeInterval = 4 * 3600

    public init() {}

    public mutating func grant(_ id: String, _ scope: ConnectorScope) {
        switch scope {
        case .once: once.insert(id)
        case .session: session.insert(id)
        case .always, .no: break
        }
    }

    /// Anything the user or Claude did; This-session grants last until `sessionIdleLimit` passes without any.
    public mutating func activity(at now: Date) {
        expireIdle(at: now)
        lastActive = now
    }

    public mutating func expireIdle(at now: Date) {
        guard let last = lastActive, now.timeIntervalSince(last) >= Self.sessionIdleLimit else { return }
        session.removeAll()
        lastActive = nil
    }

    public func allows(_ id: String, always: [String]) -> Bool {
        always.contains(id) || session.contains(id) || once.contains(id)
    }

    public func scope(of id: String, always: [String]) -> ConnectorScope? {
        always.contains(id) ? .always : session.contains(id) ? .session : once.contains(id) ? .once : nil
    }

    public mutating func taskEnded() { once.removeAll() }

    public mutating func callEnded() {
        once.removeAll()
        session.removeAll()
    }

    public mutating func revoke(_ id: String) {
        once.remove(id)
        session.remove(id)
    }
}

public struct ConnectorRequest: Sendable, Equatable {
    public var connector: Connector
    public var reason: String
    public var asked: Date

    public init(connector: Connector, reason: String, asked: Date) {
        (self.connector, self.reason, self.asked) = (connector, reason, asked)
    }

    public static let timeout: TimeInterval = 60
}

extension StepSummary {
    /// "Notion: search 'pricing'" for a connector tool call.
    static func connector(_ tool: String, _ input: [String: JSONValue]) -> String? {
        guard tool.hasPrefix("mcp__"), !tool.hasPrefix("mcp__stardive__") else { return nil }
        let parts = tool.dropFirst(5).components(separatedBy: "__")
        guard parts.count == 2 else { return nil }
        let server = parts[0].hasPrefix("plugin_") ? String(parts[0].split(separator: "_").last ?? "") : parts[0]
        let name = server.replacingOccurrences(of: "claude_ai_", with: "").replacingOccurrences(of: "_", with: " ")
        var action = parts[1]
        if let dash = action.firstIndex(of: "-") { action = String(action[action.index(after: dash)...]) }
        action = action.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ")
        let subject = ["query", "q", "text", "title", "name", "search"].lazy.compactMap { input[$0]?.string }.first
        return "\(name): \(action)" + (subject.map { " '\($0.count > 30 ? String($0.prefix(29)) + "…" : $0)'" } ?? "")
    }
}
