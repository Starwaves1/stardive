import Foundation

/// A full Claude Code agent for a subtask: the unmodified `claude -p` with the user's normal setup (the user's settings,
/// CLAUDE.md, MCP servers, connectors and permission rules). Never --bare, never skipped or loosened permissions.
public enum ClaudeCodeTask {
    public static var defaultDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: "Documents")
    }

    /// What Stardive's Claude gets back: about 2k tokens; the whole text goes to the chat history.
    public static let resultLimit = 8000

    /// `fastMode` adds only `--settings {"fastMode":true}`, which claude layers over the user's own settings.
    public static func arguments(model: String, fastMode: Bool = false) -> [String] {
        ["-p", "--model", model, "--input-format", "stream-json", "--output-format", "stream-json", "--verbose"]
            + (fastMode ? ["--settings", #"{"fastMode":true}"#] : [])
    }

    /// The user's environment minus anything that would bill an API key instead of the user's subscription.
    public static func environment(from parent: [String: String]) -> [String: String] {
        var env = parent
        for key in ["ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_BASE_URL", "CLAUDECODE", "CLAUDE_CODE_ENTRYPOINT"] {
            env[key] = nil
        }
        let home = parent["HOME"] ?? NSHomeDirectory()
        let path = (parent["PATH"] ?? "").split(separator: ":").map(String.init)
        let extra = ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
        env["PATH"] = (path + extra.filter { !path.contains($0) }).joined(separator: ":")
        return env
    }

    /// The default folder, unless the user's own words this task name the requested one (its folder name, as a word).
    /// Claude can't pick a folder the user didn't mention: a subtask runs with the user's full setup, outside the script sandbox.
    public static func directory(_ requested: String?, heard: [String]) -> URL {
        guard let requested, !requested.isEmpty else { return defaultDirectory }
        let url = expanded(requested)
        let name = words(url.lastPathComponent)
        guard !name.isEmpty, heard.contains(where: { " \(words($0)) ".contains(" \(name) ") }) else { return defaultDirectory }
        return url
    }

    public static func expanded(_ path: String) -> URL {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true).standardizedFileURL
    }

    /// The folder as the user'd read it in the request bubble, with ~ for the user's home.
    public static func shown(_ directory: URL) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return directory.path.hasPrefix(home + "/") ? "~" + directory.path.dropFirst(home.count) : directory.path
    }

    private static func words(_ text: String) -> String {
        text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: " ")
    }

    /// One subtask at a time, and not while the user is being asked about something.
    public static func busy(running: Bool, asking: Bool) -> String? {
        running || asking ? "busy: one Claude Code subtask at a time" : nil
    }

    public static func trim(_ text: String) -> String {
        guard text.count > resultLimit else { return text }
        return String(text.prefix(resultLimit)) + "\n…(cut; the full result is in Stardive's history)"
    }

    /// Starts the agent on `task`. Its events arrive on `onEvent`; `stop()` kills its whole process tree.
    public static func start(task: String, model: String, fastMode: Bool = false, directory: URL,
                             onEvent: @escaping @Sendable (AgentEvent) -> Void,
                             onExit: @escaping @Sendable (AgentSession.State) -> Void) throws -> AgentSession {
        guard let claude = ClaudeCommand.locateClaude() else { throw SessionFactory.Failure.claudeNotFound }
        guard FileManager.default.fileExists(atPath: directory.path) else { throw DesktopError("no folder \(directory.path)") }
        let session = AgentSession(command: AgentSession.Command(
            executable: claude, arguments: arguments(model: model, fastMode: fastMode),
            environment: environment(from: ProcessInfo.processInfo.environment), workingDirectory: directory.path
        ), onEvent: onEvent, onExit: onExit)
        try session.start()
        try session.send(task)
        return session
    }
}

extension StepSummary {
    /// "Claude Code: editing notes.md" for one of the subtask agent's tool calls.
    public static func claudeCode(_ tool: String, _ input: [String: JSONValue]) -> String {
        let file = (input["file_path"]?.string ?? input["path"]?.string).map { ($0 as NSString).lastPathComponent }
        let detail: String = switch tool {
        case "Edit", "MultiEdit": "editing \(file ?? "a file")"
        case "Write": "writing \(file ?? "a file")"
        case "Read": "reading \(file ?? "a file")"
        case "Bash": "running " + String((input["command"]?.string ?? "").prefix(40))
        case "Grep", "Glob": "searching files"
        case "WebSearch": "searching the web for '\(String((input["query"]?.string ?? "").prefix(30)))'"
        case "WebFetch": "reading " + (input["url"]?.string.flatMap { URL(string: $0)?.host() } ?? "a page")
        default: describe(tool, input) ?? tool
        }
        return "Claude Code: \(detail)"
    }
}
