import StardiveCore
import Foundation

/// `stardive run [--fake DIR] [--actions FILE] [--overlay SOCKET] [--followup TEXT --after N] [--results N] [--capture FILE] [--call] TASK`
/// (`--after 0`: send the follow-up when the first result arrives; `--capture`: append each raw result line to FILE)
/// Headless: runs one task and prints timestamped events. Used for the fake-screen spike.
/// A `--fake` run saves no transcript, so it can't be resumed later; one that itself resumes a session still saves.
enum RunCommand {
    static func run(_ args: [String]) async -> Never {
        var options = SessionOptions()
        var followup: String?
        var followupAfter = 1
        var results = 1
        var stopAfter: Double?
        var capture: String?
        var task: [String] = []
        var i = 0
        while i < args.count {
            switch args[i] {
            case "--fake": options.fakeFixture = args[i + 1]; i += 1
            case "--actions": options.actionLog = args[i + 1]; i += 1
            case "--model": options.model = args[i + 1]; i += 1
            case "--followup": followup = args[i + 1]; i += 1
            case "--after": followupAfter = Int(args[i + 1]) ?? 1; i += 1
            case "--results": results = Int(args[i + 1]) ?? 1; i += 1
            case "--overlay": options.overlay = args[i + 1]; i += 1
            case "--stop-after": stopAfter = Double(args[i + 1]); i += 1
            case "--capture": capture = args[i + 1]; i += 1
            case "--call": options.call = true
            case "--resume": options.resume = args[i + 1]; i += 1
            case "--connector":
                let resolver = ServerResolver()
                let found = resolver.addingLocalServers(to: ConnectorDiscovery.load { try ConnectorDiscovery.claudeList() })
                let all = found.connectors
                options.connectors = all.filter { $0.name.lowercased() == args[i + 1].lowercased() }
                options.hiddenConnectors = all.filter { !options.connectors.contains($0) }
                options.servers = Dictionary(uniqueKeysWithValues: options.connectors.compactMap { c in resolver.definition(for: c).map { (c.id, $0) } })
                options.catalog = ConnectorCatalog.text(found, always: [], tools: [])
                i += 1
            default: task.append(args[i])
            }
            i += 1
        }

        options.savesTranscript = options.fakeFixture == nil || options.resume != nil

        let (followupText, followupAt, resultsToWait, fixed, stopDelay, captureFile) = (followup, followupAfter, results, options, stopAfter, capture)
        let start = Date()
        let stamp: @Sendable () -> String = { String(format: "%7.2fs", Date().timeIntervalSince(start)) }
        let box = SessionBox()
        let session: AgentSession
        do {
            session = try SessionFactory.make(options: options, onEvent: { event in
                print("\(stamp()) \(describe(event))")
                fflush(stdout)
                switch event {
                case .toolCall(_, "Bash", _):
                    guard let stopDelay else { break }
                    Task.detached { await stopAndTime(box, after: stopDelay, stamp: stamp) }
                case .toolResult:
                    if let followup = followupText, box.countResult() == followupAt {
                        print("\(stamp()) >> follow-up: \(followup)")
                        Task {
                            let (text, jpeg) = await glimpse(followup, fixed, newSession: false)
                            try? box.session?.send(text, jpeg: jpeg)
                        }
                    }
                case .usage(let result):
                    if let captureFile, let handle = FileHandle(forWritingAtPath: captureFile) ?? {
                        FileManager.default.createFile(atPath: captureFile, contents: nil)
                        return FileHandle(forWritingAtPath: captureFile)
                    }() {
                        handle.seekToEndOfFile()
                        handle.write(result.lineData)
                        handle.closeFile()
                    }
                case .finished:
                    guard box.countFinished() >= resultsToWait else {
                        if let followup = followupText, followupAt == 0, box.countResult() == 1 {
                            print("\(stamp()) >> follow-up: \(followup)")
                            Task {
                                let (text, jpeg) = await glimpse(followup, fixed, newSession: false)
                                try? box.session?.send(text, jpeg: jpeg)
                            }
                        }
                        break
                    }
                    box.session?.stop()
                    DispatchQueue.global().asyncAfter(deadline: .now() + 2) { exit(0) }
                default: break
                }
            }, onExit: { state in
                print("\(stamp()) exited \(state)")
                if let tail = box.session?.stderrTail, !tail.isEmpty { print("stderr: \(tail)") }
                exit(state == .stopped ? 0 : 1)
            })
            box.session = session
            try session.start()
            let (text, jpeg) = await glimpse(task.joined(separator: " "), options, newSession: true)
            print("\(stamp()) >> task \(jpeg.map { "with a \($0.count / 1024) KB frame" } ?? "without a frame")")
            try session.send(text, jpeg: jpeg)
        } catch {
            print("error: \(error)")
            exit(1)
        }
        while true { try? await Task.sleep(for: .seconds(3600)) }
    }

    /// Stops the session `delay` seconds into a script and reports how long its whole process tree took to die.
    static func stopAndTime(_ box: SessionBox, after delay: Double, stamp: @Sendable () -> String) async {
        try? await Task.sleep(for: .seconds(delay))
        guard let session = box.session else { return }
        let tree = ProcessTree.descendants(of: session.pid)
        let start = ContinuousClock.now
        session.stop()
        while tree.contains(where: { kill($0, 0) == 0 && !isZombie($0) }) { try? await Task.sleep(for: .milliseconds(2)) }
        print("\(stamp()) >> stop: \(tree.count) processes under claude gone in \(ContinuousClock.now - start)")
        try? await Task.sleep(for: .seconds(2))
        exit(0)
    }

    private static func isZombie(_ pid: pid_t) -> Bool {
        var info = proc_bsdinfo()
        let size = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size))
        return size > 0 && info.pbi_status == SZOMB
    }

    static func glimpse(_ text: String, _ options: SessionOptions, newSession: Bool) async -> (String, Data?) {
        let desktop: (any Desktop)? = options.fakeFixture.flatMap { try? FakeDesktop(path: URL(fileURLWithPath: $0), actionLog: nil) }
        let display = try? await desktop?.defaultDisplay()
        let shot = try? await desktop?.screenshot(display: 1)
        return Glimpse.attach(text, shot: shot, display: display, seen: SeenFrames(), newSession: newSession)
    }

    static func usageLine(_ result: JSONValue) -> String {
        var meter = UsageMeter()
        return meter.record(result, steps: 0, at: Date())?.line ?? "?"
    }

    static func describe(_ event: AgentEvent) -> String {
        switch event {
        case .session(let id):
            "session \(id)"
        case .started(let model, let tools, let servers):
            "started model=\(model) tools=\(tools) mcp=\(servers)"
        case .retrying(let attempt, let status):
            "retrying attempt=\(attempt) status=\(status.map(String.init) ?? "none")"
        case .text(let text):
            "say: \(text)"
        case .toolCall(_, let name, let input):
            "call \(name) \(input.filter { $0.key != "text" }.mapValues { $0.double.map { String(Int($0)) } ?? $0.string ?? "?" })"
        case .toolResult(_, let isError, let text):
            "result\(isError ? " ERROR" : ""): \(text.prefix(160))"
        case .usage(let result):
            "usage " + usageLine(result)
        case .finished(let isError, let result, let turns, let ms):
            "finished error=\(isError) turns=\(turns) \(ms)ms: \(result.prefix(200))"
        }
    }
}

final class SessionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var results = 0
    private var _session: AgentSession?

    var session: AgentSession? {
        get { lock.withLock { _session } }
        set { lock.withLock { _session = newValue } }
    }

    private var finished = 0

    func countResult() -> Int { lock.withLock { results += 1; return results } }
    func countFinished() -> Int { lock.withLock { finished += 1; return finished } }
}
