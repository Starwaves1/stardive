import Darwin
import StardiveCore
import Foundation

/// `stardive mcp [--fake DIR] [--actions FILE] [--owner PID] [--overlay SOCKET]`: the stdio MCP server claude launches.
enum MCPCommand {
    static func run(_ args: [String]) async -> Never {
        let fake = value(args, "--fake")
        let owner = value(args, "--owner").flatMap { pid_t($0) }
        let log: @Sendable (String) -> Void = { StardiveLog.shared.write("mcp", $0) }

        exitWhenGone(getppid())
        if let owner { exitWhenGone(owner) }
        log("start fake=\(fake != nil) parent=\(getppid()) owner=\(owner.map(String.init) ?? "-") responsible=\(responsibleProcess())")

        let desktop: any Desktop
        do {
            if let fake {
                desktop = try FakeDesktop(path: URL(fileURLWithPath: fake), actionLog: value(args, "--actions").map(URL.init(fileURLWithPath:)))
            } else {
                desktop = LiveDesktop(stardivePID: owner)
            }
        } catch {
            log("cannot start: \(error)")
            exit(1)
        }
        let overlay = SocketOverlay(path: value(args, "--overlay") ?? OverlaySocket.defaultPath)
        await MCPServer(tools: StardiveTools(desktop: desktop, overlay: overlay,
                                                    memory: args.contains("--no-memory") ? nil : MemoryStore(),
                                                    subtaskOverlay: SocketOverlay(path: value(args, "--overlay") ?? OverlaySocket.defaultPath, timeout: 3600),
                                                    onCall: args.contains("--call"),
                                                    log: log)).run()
        log("stdin closed, exiting")
        exit(0)
    }

    private static func value(_ args: [String], _ flag: String) -> String? {
        guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    nonisolated(unsafe) private static var watchers: [DispatchSourceProcess] = []

    private static func exitWhenGone(_ pid: pid_t) {
        guard pid > 1, kill(pid, 0) == 0 else { exit(0) }
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global())
        source.setEventHandler { exit(0) }
        source.resume()
        watchers.append(source)
    }

    /// The process TCC charges for this one's screen and input access, as "pid path".
    static func responsibleProcess() -> String {
        typealias Fn = @convention(c) (pid_t) -> pid_t
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") else {
            return "unknown"
        }
        let pid = unsafeBitCast(sym, to: Fn.self)(getpid())
        var path = [UInt8](repeating: 0, count: Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &path, UInt32(path.count))
        return "\(pid) \(String(decoding: path.prefix(Int(max(length, 0))), as: UTF8.self))"
    }
}
