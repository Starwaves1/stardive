import Foundation

public struct SessionOptions: Sendable {
    public var fakeFixture: String?
    public var actionLog: String?
    public var model = "sonnet"
    /// Opus Fast: claude's `fastMode` setting.
    public var fastMode = false
    /// The session belongs to a hands-free call.
    public var call = false
    /// Whose index goes in the system prompt; nil leaves memory out.
    public var memory: MemoryStore? = MemoryStore()
    public var scripts = true
    public var overlay = OverlaySocket.defaultPath
    /// claude.ai connectors this session may use, and the rest of the available ones, which it can't.
    public var connectors: [Connector] = []
    public var hiddenConnectors: [Connector] = []
    /// The connector catalog for the system prompt.
    public var catalog: String?
    /// Definitions of granted plugin and own servers, by connector id. In memory only; never logged.
    public var servers: [String: JSONValue] = [:]
    /// Continue this claude conversation (its transcript in ~/.claude/projects) instead of starting a new one.
    public var resume: String?
    /// Must stay on for any session that may be resumed.
    public var savesTranscript = true

    public init(fakeFixture: String? = nil, actionLog: String? = nil) {
        self.fakeFixture = fakeFixture
        self.actionLog = actionLog
    }
}

extension StardiveSettings {
    /// The parts of Settings a new claude session takes: model, scripts, memory.
    public func sessionOptions(_ base: SessionOptions) -> SessionOptions {
        var options = base
        options.model = model.cliModel
        options.fastMode = model.isFastMode
        options.scripts = scripts
        options.memory = memory ? (base.memory ?? MemoryStore()) : nil
        return options
    }
}

public enum SessionFactory {
    /// Where Stardive's claude sessions run, and the one Stardive folder scripts may write to.
    public static var workingDirectory: URL { StardiveLog.directory.appending(path: "scratch") }

    public enum Failure: Error, CustomStringConvertible {
        case claudeNotFound
        public var description: String { "claude CLI not found in ~/.local/bin, ~/.claude/local, /opt/homebrew/bin or /usr/local/bin" }
    }

    /// A session whose MCP server is this same binary run as `stardive mcp`, owned by this process.
    public static func make(
        options: SessionOptions,
        onEvent: @escaping @Sendable (AgentEvent) -> Void,
        onExit: @escaping @Sendable (AgentSession.State) -> Void
    ) throws -> AgentSession {
        guard let claude = ClaudeCommand.locateClaude() else { throw Failure.claudeNotFound }
        let me = Bundle.main.executablePath ?? CommandLine.arguments[0]
        var mcpArgs = ["mcp", "--owner", String(getpid())]
        if let fake = options.fakeFixture { mcpArgs += ["--fake", absolute(fake)] }
        if let log = options.actionLog { mcpArgs += ["--actions", absolute(log)] }
        if options.memory == nil { mcpArgs.append("--no-memory") }
        if options.call { mcpArgs.append("--call") }
        mcpArgs += ["--overlay", options.overlay]
        let scripts = options.scripts
        if scripts { try ActKit.install(binary: me) }

        let workdir = workingDirectory
        try FileManager.default.createDirectory(at: workdir, withIntermediateDirectories: true)

        let runFiles = RunFiles()
        let (arguments, files) = try runFiles.externalize(
            ClaudeCommand.arguments(mcpExecutable: me, mcpArguments: mcpArgs, model: options.model, fastMode: options.fastMode, call: options.call,
                                              memoryIndex: options.memory.flatMap { store in (try? store.prepare()).map { store.index() } },
                                              scripts: scripts, socket: options.overlay,
                                              connectors: options.connectors, hiddenConnectors: options.hiddenConnectors,
                                              catalog: options.catalog, servers: options.servers, resume: options.resume,
                                              savesTranscript: options.savesTranscript))
        let command = AgentSession.Command(
            executable: claude,
            arguments: arguments,
            environment: ClaudeCommand.environment(from: ProcessInfo.processInfo.environment)
                .merging(scripts ? ActKit.environment(owner: getpid(), fake: options.fakeFixture.map(absolute),
                                                      actionLog: options.actionLog.map(absolute), overlay: options.overlay) : [:]) { _, new in new }
                .merging(scripts ? ["PATH": ActKit.binDirectory.path + ":" + (ClaudeCommand.environment(from: ProcessInfo.processInfo.environment)["PATH"] ?? "")] : [:]) { _, new in new },
            workingDirectory: workdir.path
        )
        return AgentSession(command: command, onEvent: onEvent, onExit: cleaningUp(files, with: runFiles, then: onExit))
    }

    /// Deletes a session's run files when its process is gone, however it ended.
    public static func cleaningUp(_ files: [URL], with runFiles: RunFiles,
                                  then onExit: @escaping @Sendable (AgentSession.State) -> Void) -> @Sendable (AgentSession.State) -> Void {
        { state in
            runFiles.remove(files)
            onExit(state)
        }
    }

    private static func absolute(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
    }
}
