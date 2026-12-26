import Darwin
import Foundation

/// One `claude -p` process for one task. It runs in its own process group so `stop()`
/// takes the MCP server down with it. Stop is final: later events are dropped and `send` throws.
public final class AgentSession: @unchecked Sendable {
    public struct Command: Sendable {
        public var executable: String
        public var arguments: [String]
        public var environment: [String: String]
        public var workingDirectory: String

        public init(executable: String, arguments: [String], environment: [String: String], workingDirectory: String) {
            self.executable = executable
            self.arguments = arguments
            self.environment = environment
            self.workingDirectory = workingDirectory
        }
    }

    public enum State: Sendable, Equatable {
        case notStarted
        case running
        case stopped
        case exited(status: Int32)
    }

    public enum SessionError: Error, Equatable {
        case notRunning
        case spawnFailed(errno: Int32)
        /// claude didn't read the message within `sendTimeout`.
        case timedOut
        /// An earlier send stopped partway, so claude's stdin ends in half a line: anything sent now would be read as
        /// part of it. The session is of no further use; stop it and start another.
        case brokenStream
    }

    private let command: Command
    private let onEvent: @Sendable (AgentEvent) -> Void
    private let onExit: @Sendable (State) -> Void
    private let lock = NSLock()
    /// Keeps two messages from interleaving while one waits for room in the pipe.
    private let sendLock = NSLock()
    private var _state: State = .notStarted
    private var _pid: pid_t = 0
    private var stdinFD: Int32 = -1
    private var _stderrTail = Data()
    private var broken = false
    private let sendTimeout: Duration
    /// Stardive itself: its processes under claude are asked to leave instead of killed outright.
    private let ownExecutable: String?
    private let leaveWait: DispatchTimeInterval

    public init(
        command: Command,
        onEvent: @escaping @Sendable (AgentEvent) -> Void,
        onExit: @escaping @Sendable (State) -> Void = { _ in },
        sendTimeout: Duration = AgentSession.sendTimeout,
        ownExecutable: String? = Bundle.main.executablePath,
        leaveWait: DispatchTimeInterval = AgentSession.leaveWait
    ) {
        self.command = command
        self.onEvent = onEvent
        self.onExit = onExit
        self.sendTimeout = sendTimeout
        self.ownExecutable = ownExecutable
        self.leaveWait = leaveWait
    }

    public var state: State { lock.withLock { _state } }
    public var pid: pid_t { lock.withLock { _pid } }
    public var stderrTail: String { lock.withLock { String(decoding: _stderrTail, as: UTF8.self) } }

    public func start() throws {
        try lock.withLock {
            guard _state == .notStarted else { throw SessionError.notRunning }
            let (pid, stdin, stdout, stderr) = try spawn()
            _pid = pid
            stdinFD = stdin
            _state = .running
            Thread.detachNewThread { [self] in readLines(stdout) }
            Thread.detachNewThread { [self] in readStderr(stderr) }
        }
    }

    /// How long a message may wait for claude to read stdin (it reads nothing while it starts up).
    public static let sendTimeout: Duration = .seconds(30)

    /// Blocks until the whole message is in the pipe. stdin is non-blocking so that Stop never waits on a full pipe:
    /// when it is full the lock is let go between tries, and a Stop meanwhile ends the send with `notRunning`.
    /// A send that fails after writing part of the message leaves the session broken: later sends throw `brokenStream`.
    public func send(_ text: String, jpeg: Data? = nil) throws {
        let data = StreamJSON.userMessage(text, jpeg: jpeg)
        let deadline = ContinuousClock.now + sendTimeout
        try sendLock.withLock {
            guard !lock.withLock({ broken }) else { throw SessionError.brokenStream }
            var offset = 0
            do {
                while offset < data.count {
                    let n: Int = try lock.withLock {
                        guard _state == .running, stdinFD >= 0 else { throw SessionError.notRunning }
                        let n = data.withUnsafeBytes { write(stdinFD, $0.baseAddress! + offset, $0.count - offset) }
                        guard n > 0 || errno == EAGAIN else { throw SessionError.notRunning }
                        return max(n, 0)
                    }
                    offset += n
                    if n == 0 {
                        guard ContinuousClock.now < deadline else { throw SessionError.timedOut }
                        usleep(10_000)
                    }
                }
            } catch {
                if offset > 0 { lock.withLock { broken = true } }
                throw error
            }
        }
    }

    /// How long Stardive's own processes under claude get to leave: one of them may have the user's keyboard in Claude's window right now, and
    /// on a slow Mac takes a second to give it back. It does nothing else meanwhile. (With 0.5 s, 1 stop in 14 left it there.)
    public static let leaveWait: DispatchTimeInterval = .seconds(2)

    /// Kills claude and everything it runs at once, except Stardive's own processes: they are asked to leave, which they do right
    /// away or after the turn in flight, and are killed `leaveWait` later. Safe to call repeatedly.
    public func stop() {
        lock.withLock {
            guard _state == .running else { return }
            _state = .stopped
            let tree = Set(ProcessTree.descendants(of: _pid) + ProcessTree.group(_pid)).subtracting([_pid])
            let own = tree.filter { pid in ownExecutable.map { ProcessTree.isRunning($0, pid) } ?? false }
            for pid in own { kill(pid, SIGTERM) }
            kill(_pid, SIGKILL)
            // Twice: one of them may have started another in between.
            for pid in tree.subtracting(own) { kill(pid, SIGKILL) }
            for pid in Set(ProcessTree.group(_pid)).subtracting(own) { kill(pid, SIGKILL) }
            closeStdin()
            guard !own.isEmpty else { return }
            let started = own.map { ($0, ProcessTree.started($0)) }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + leaveWait) {
                // The same process still, not a later one by its number.
                for (pid, start) in started where start != nil && ProcessTree.started(pid) == start { kill(pid, SIGKILL) }
            }
        }
    }

    private func closeStdin() {
        if stdinFD >= 0 { close(stdinFD); stdinFD = -1 }
    }

    private func spawn() throws -> (pid_t, Int32, Int32, Int32) {
        var inPipe: [Int32] = [0, 0], outPipe: [Int32] = [0, 0], errPipe: [Int32] = [0, 0]
        guard pipe(&inPipe) == 0, pipe(&outPipe) == 0, pipe(&errPipe) == 0 else {
            throw SessionError.spawnFailed(errno: errno)
        }
        _ = fcntl(inPipe[1], F_SETNOSIGPIPE, 1)
        _ = fcntl(inPipe[1], F_SETFL, fcntl(inPipe[1], F_GETFL) | O_NONBLOCK)

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, inPipe[0], 0)
        posix_spawn_file_actions_adddup2(&actions, outPipe[1], 1)
        posix_spawn_file_actions_adddup2(&actions, errPipe[1], 2)
        posix_spawn_file_actions_addchdir_np(&actions, command.workingDirectory)

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawnattr_setpgroup(&attr, 0)

        let argv = ([command.executable] + command.arguments).map { strdup($0) } + [nil]
        let envp = command.environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }

        var pid: pid_t = 0
        let rc = posix_spawn(&pid, command.executable, &actions, &attr, argv, envp)
        close(inPipe[0]); close(outPipe[1]); close(errPipe[1])
        guard rc == 0 else {
            close(inPipe[1]); close(outPipe[0]); close(errPipe[0])
            throw SessionError.spawnFailed(errno: rc)
        }
        return (pid, inPipe[1], outPipe[0], errPipe[0])
    }

    private func readLines(_ fd: Int32) {
        var lines = LineBuffer()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n <= 0 { break }
            for line in lines.append(buffer[0..<n]) { deliver(StreamJSON.events(fromLine: line)) }
        }
        close(fd)
        reap()
    }

    private func deliver(_ events: [AgentEvent]) {
        for event in events {
            guard state == .running else { return }
            onEvent(event)
        }
    }

    private func readStderr(_ fd: Int32) {
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n <= 0 { break }
            lock.withLock {
                _stderrTail.append(contentsOf: buffer[0..<n])
                if _stderrTail.count > 8192 { _stderrTail = _stderrTail.suffix(8192) }
            }
        }
        close(fd)
    }

    private func reap() {
        let pid = self.pid
        var status: Int32 = 0
        while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
        let final: State = lock.withLock {
            closeStdin()
            if _state == .running {
                let code = (status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
                _state = .exited(status: code)
            }
            return _state
        }
        onExit(final)
    }
}

/// Joins the chunks of a byte stream into lines. A line can be megabytes (a screenshot in a tool result), so each byte
/// is searched for a newline once, when it arrives.
struct LineBuffer {
    /// The unfinished last line. It never holds a newline.
    private var partial: [UInt8] = []

    /// The lines `chunk` completes, without their newlines.
    mutating func append(_ chunk: ArraySlice<UInt8>) -> [String] {
        var lines: [String] = []
        var rest = chunk
        while let newline = rest.firstIndex(of: 0x0A) {
            partial += rest[..<newline]
            lines.append(String(decoding: partial, as: UTF8.self))
            partial.removeAll(keepingCapacity: true)
            rest = rest[(newline + 1)...]
        }
        partial += rest
        return lines
    }
}

/// Every process below one, found by walking child lists, so scripts that left claude's process group die too.
public enum ProcessTree {
    public static func parent(of pid: pid_t) -> pid_t? {
        var info = proc_bsdinfo()
        let size = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size))
        return size > 0 ? pid_t(info.pbi_ppid) : nil
    }

    /// The `stardive mcp` server claude started: claude's own child running `executable`. If a script exec'd another
    /// copy under claude since, the earliest started is the real one.
    public static func mcpServer(under claude: pid_t, executable: String) -> pid_t? {
        let children = children(of: claude).compactMap { pid in
            path(of: pid).map { (pid: pid, path: $0, started: started(pid) ?? .infinity) }
        }
        return earliest(children, running: executable)
    }

    static func earliest(_ candidates: [(pid: pid_t, path: String, started: Double)], running executable: String) -> pid_t? {
        let want = URL(fileURLWithPath: executable).resolvingSymlinksInPath().path
        return candidates.filter { URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().path == want }
            .min { ($0.started, $0.pid) < ($1.started, $1.pid) }?.pid
    }

    static func isRunning(_ executable: String, _ pid: pid_t) -> Bool {
        let resolved = { (path: String) in URL(fileURLWithPath: path).resolvingSymlinksInPath().path }
        return path(of: pid).map { resolved($0) == resolved(executable) } ?? false
    }

    /// Every process in the group `id`.
    static func group(_ id: pid_t) -> [pid_t] {
        var members = [pid_t](repeating: 0, count: 256)
        let count = proc_listpgrppids(id, &members, Int32(members.count * MemoryLayout<pid_t>.size))
        return Array(members.prefix(max(0, Int(count)))).filter { $0 > 0 }
    }

    static func children(of pid: pid_t) -> [pid_t] {
        var children = [pid_t](repeating: 0, count: 256)
        let count = proc_listchildpids(pid, &children, Int32(children.count * MemoryLayout<pid_t>.size))
        return Array(children.prefix(max(0, Int(count)))).filter { $0 > 0 }
    }

    static func path(of pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    static func started(_ pid: pid_t) -> Double? {
        var info = proc_bsdinfo()
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size)) > 0 else { return nil }
        return Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1e6
    }

    public static func descendants(of pid: pid_t) -> [pid_t] {
        var out: [pid_t] = []
        var queue = [pid]
        while let parent = queue.popLast() {
            let found = children(of: parent)
            out += found
            queue += found
        }
        return out
    }
}
