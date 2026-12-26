import Darwin
import Foundation
import Testing
@testable import StardiveCore

/// Runs AgentSession against small shell scripts standing in for `claude`. One at a time: all at once, their blocking sends and process
/// starts hold up the whole run's first half second, and tests elsewhere that watch for something 60 ms long miss it.
@Suite(.serialized, .deadlockLimit)
struct AgentSessionTests {
    final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _events: [AgentEvent] = []
        private var _exit: AgentSession.State?
        func add(_ e: AgentEvent) { lock.withLock { _events.append(e) } }
        func exited(_ s: AgentSession.State) { lock.withLock { _exit = s } }
        var events: [AgentEvent] { lock.withLock { _events } }
        var exit: AgentSession.State? { lock.withLock { _exit } }
    }

    func session(_ script: String, _ rec: Recorder, sendTimeout: Duration = AgentSession.sendTimeout) throws -> AgentSession {
        let dir = FileManager.default.temporaryDirectory.appending(path: "stardive-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return AgentSession(
            command: .init(executable: "/bin/sh", arguments: ["-c", script], environment: ["PATH": "/usr/bin:/bin"], workingDirectory: dir.path),
            onEvent: rec.add, onExit: rec.exited, sendTimeout: sendTimeout
        )
    }

    func eventually(_ timeout: Duration = .seconds(5), _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    @Test func deliversEventsInOrderThenExits() async throws {
        let rec = Recorder()
        let s = try session(#"""
        echo '{"type":"assistant","message":{"content":[{"type":"text","text":"one"}]}}'
        echo 'garbage'
        echo '{"type":"result","subtype":"success","is_error":false,"result":"done","num_turns":1,"duration_ms":5}'
        exit 3
        """#, rec)
        try s.start()
        #expect(await eventually { rec.exit != nil })
        #expect(rec.events == [.text("one"), .finished(isError: false, result: "done", turns: 1, durationMs: 5)])
        #expect(rec.exit == .exited(status: 3))
        #expect(throws: AgentSession.SessionError.notRunning) { try s.send("late") }
    }

    /// The lines in `text`, fed `size` bytes at a time.
    func lines(_ text: String, chunk size: Int) -> [String] {
        let bytes = Array(text.utf8)
        var buffer = LineBuffer()
        return stride(from: 0, to: bytes.count, by: size).flatMap { buffer.append(bytes[$0..<min($0 + size, bytes.count)]) }
    }

    /// Lines split anywhere (in the middle of a character too), several in one chunk, empty ones, and an unfinished last one, which is dropped.
    @Test(arguments: 1...20) func linesComeOutWholeHoweverTheyWereSplit(_ size: Int) {
        #expect(lines("one\n\n\ntwo é🌠\nthree\nhalf", chunk: size) == ["one", "", "", "two é🌠", "three"])
        #expect(lines("\n", chunk: size) == [""])
        #expect(lines("half", chunk: size) == [])
    }

    @Test func aLargeLineInSmallChunksComesOutWhole() {
        let large = String(repeating: "0123456789abcdef", count: 20_000)
        #expect(lines("before\n\(large)\nafter\n", chunk: 1000) == ["before", large, "after"])
    }

    /// Through the pipe, where reads end wherever they end; the line cut short by the exit is dropped.
    @Test func aLargeLineBetweenSmallOnesIsDelivered() async throws {
        let rec = Recorder()
        let s = try session(#"""
        text() { printf '{"type":"assistant","message":{"content":[{"type":"text","text":"'; cat; printf '"}]}}'; }
        printf one | text; printf '\n\n'
        head -c 400000 /dev/zero | tr '\0' x | text; echo
        printf two | text; echo
        printf cut | text
        """#, rec)
        try s.start()
        #expect(await eventually { rec.exit != nil })
        #expect(rec.events == [.text("one"), .text(String(repeating: "x", count: 400_000)), .text("two")])
    }

    @Test func sendWritesStreamJSONToStdin() async throws {
        let rec = Recorder()
        let s = try session(#"""
        read line
        case "$line" in *'"content":"open notes"'*) echo '{"type":"assistant","message":{"content":[{"type":"text","text":"heard it"}]}}';; esac
        """#, rec)
        try s.start()
        try s.send("open notes")
        #expect(await eventually { rec.exit != nil })
        #expect(rec.events == [.text("heard it")])
    }

    @Test func stopKillsTheWholeProcessGroupAndIsFinal() async throws {
        let rec = Recorder()
        let pidFile = FileManager.default.temporaryDirectory.appending(path: "stardive-grandchild-\(UUID().uuidString)")
        let s = try session("""
        sleep 300 &
        echo $! > '\(pidFile.path)'
        while true; do echo '{"type":"assistant","message":{"content":[{"type":"text","text":"tick"}]}}'; sleep 0.01; done
        """, rec)
        try s.start()
        #expect(await eventually { rec.events.count >= 3 })
        let grandchild = pid_t(try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines))!
        #expect(kill(grandchild, 0) == 0)

        s.stop()
        let countAtStop = rec.events.count
        #expect(s.state == .stopped)
        #expect(throws: AgentSession.SessionError.notRunning) { try s.send("do it anyway") }
        #expect(await eventually { rec.exit == .stopped })
        #expect(await eventually { kill(grandchild, 0) != 0 })
        #expect(kill(s.pid, 0) != 0)
        try await Task.sleep(for: .milliseconds(100))
        #expect(rec.events.count == countAtStop)
        s.stop()
        #expect(s.state == .stopped)
    }

    /// Stardive's own process under claude may have the user's keyboard in Claude's window: it gets to leave, everything else dies at once.
    /// One that won't leave is killed too.
    @Test(arguments: [true, false]) func stopLetsStardivesOwnProcessLeave(_ leaves: Bool) async throws {
        let rec = Recorder()
        let dir = FileManager.default.temporaryDirectory.appending(path: "stardive-own-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let trap = leaves ? "sleep 0.2; touch '\(dir.path)/left'; exit" : ""
        let own = "echo $$ > '\(dir.path)/own'; trap \"\(trap)\" TERM; while true; do sleep 0.02; done"
        try own.write(to: dir.appending(path: "own.sh"), atomically: true, encoding: .utf8)
        let s = AgentSession(
            command: .init(executable: "/bin/bash", arguments: ["-c", "/bin/zsh '\(dir.path)/own.sh' & sleep 300 & echo $! > '\(dir.path)/other'; wait"],
                           environment: ["PATH": "/usr/bin:/bin"], workingDirectory: dir.path),
            onEvent: rec.add, onExit: rec.exited, ownExecutable: "/bin/zsh",
            leaveWait: leaves ? AgentSession.leaveWait : .milliseconds(200))
        try s.start()
        func pid(_ name: String) -> pid_t? {
            (try? String(contentsOf: dir.appending(path: name), encoding: .utf8)).flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        }
        #expect(await eventually { pid("own") != nil && pid("other") != nil })
        try await Task.sleep(for: .milliseconds(100))
        let (ownPID, other) = (try #require(pid("own")), try #require(pid("other")))
        s.stop()
        #expect(await eventually(.milliseconds(150)) { kill(other, 0) != 0 })
        #expect(await eventually { kill(ownPID, 0) != 0 })
        #expect(FileManager.default.fileExists(atPath: dir.appending(path: "left").path) == leaves)
    }

    /// claude takes a second or more to start reading stdin, and the first message carries a screen frame far larger
    /// than a pipe holds (64 KB). It waits for room instead of failing as "not running".
    @Test func aMessageLargerThanThePipeWaitsForClaudeToRead() async throws {
        let rec = Recorder()
        let s = try session(#"""
        sleep 0.2
        line=$(head -n 1 | wc -c | tr -d ' ')
        echo "{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"got $line\"}]}}"
        """#, rec)
        try s.start()
        let frame = Data(repeating: 0xAB, count: 200_000)
        try s.send("look at this", jpeg: frame)
        #expect(await eventually { rec.exit != nil })
        guard case .text(let got)? = rec.events.first else { Issue.record("no reply: \(rec.events)"); return }
        #expect(Int(got.dropFirst(4))! > 200_000)
    }

    /// While a send waits for room in the pipe, Stop still kills claude at once and the send gives up.
    @Test func stopWinsOverASendWaitingOnAFullPipe() async throws {
        let rec = Recorder()
        let s = try session("sleep 300", rec)
        try s.start()
        let sending = Task.detached { () -> Bool in
            do { try s.send("big", jpeg: Data(repeating: 1, count: 500_000)); return true } catch { return false }
        }
        try await Task.sleep(for: .milliseconds(300))
        let start = ContinuousClock.now
        s.stop()
        #expect(ContinuousClock.now - start < .milliseconds(200))
        #expect(await sending.value == false)
        #expect(await eventually { rec.exit == .stopped })
    }

    /// claude never reads: the send gives up after its timeout. Part of the message may already be in the pipe, so
    /// anything sent later would be glued to half a line; the session refuses it.
    @Test func aSendThatTimesOutPartwayLeavesTheSessionUnusable() async throws {
        let rec = Recorder()
        let s = try session("sleep 300", rec, sendTimeout: .milliseconds(300))
        try s.start()
        defer { s.stop() }
        #expect(throws: AgentSession.SessionError.timedOut) { try s.send("big", jpeg: Data(repeating: 1, count: 500_000)) }
        #expect(throws: AgentSession.SessionError.brokenStream) { try s.send("follow-up") }
    }

    @Test func spawnFailureThrows() throws {
        let rec = Recorder()
        let s = AgentSession(
            command: .init(executable: "/nonexistent/claude", arguments: [], environment: [:], workingDirectory: "/"),
            onEvent: rec.add
        )
        #expect(throws: AgentSession.SessionError.self) { try s.start() }
    }
}
