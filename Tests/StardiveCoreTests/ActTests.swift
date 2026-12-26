import Foundation
import Testing
@testable import StardiveCore

struct ActTests {
    @Test func argumentsComeAsJSONOrWords() throws {
        #expect(try ActKit.arguments("click", ["152", "240"]) == ["x": .number(152), "y": .number(240)])
        #expect(try ActKit.arguments("click", [#"{"x": 1, "y": 2, "count": 2}"#]) == ["x": .number(1), "y": .number(2), "count": .number(2)])
        #expect(try ActKit.arguments("find_text", ["Send"]) == ["text": .string("Send")])
        #expect(try ActKit.arguments("key", ["cmd+s"]) == ["combo": .string("cmd+s")])
        #expect(try ActKit.arguments("screenshot", []) == [:])
        #expect(throws: DesktopError.self) { try ActKit.arguments("click", ["1", "2", "3"]) }
        #expect(throws: DesktopError.self) { try ActKit.arguments("click", ["{not json"]) }
    }

    @Test func repeatedStepsCollapse() {
        var h = ChatHistory()
        let t0 = Date(timeIntervalSince1970: 0)
        h.userSaid("click all ten", at: t0)
        for _ in 0..<40 { h.step("clicked", at: t0) }
        h.step("pressed return", at: t0)
        h.step("clicked", at: t0)
        h.step("clicked", at: t0)
        #expect(h.entries.last?.kind == .stardive(text: "", steps: ["clicked ×40", "pressed return", "clicked ×2"]))
    }

    @Test func fixtureProcessesShareOneScreen() async throws {
        let state = FileManager.default.temporaryDirectory.appending(path: "stardive-frame-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: state) }
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(path: "../../fixtures/targets").standardized
        let first = try FakeDesktop(path: fixture, actionLog: nil, stateFile: state)
        await first.click(at: CGPoint(x: 152, y: 240), button: .left, count: 1)
        let second = try FakeDesktop(path: fixture, actionLog: nil, stateFile: state)
        #expect(await second.frameIndex == 1)
        await second.click(at: CGPoint(x: 332, y: 240), button: .left, count: 1)
        #expect(await first.frameIndex == 2)
    }

    @Test func scriptsMayReachOnlyStardivesOwnSocket() {
        let settings = ClaudeCommand.scriptSettings(socket: "/tmp/stardive-test.sock")
        #expect(settings["sandbox"]?["network"]?["allowUnixSockets"] == .array(["/tmp/stardive-test.sock"]))
        #expect(settings["sandbox"]?["network"]?["allowedDomains"] == .array([]))
        let prompt = ClaudeCommand.arguments(mcpExecutable: "/x", mcpArguments: []).joined()
        #expect(prompt.contains("Scripts can't see the screen, click or type"))
    }

    @Test func theScriptKitIsInstalledAndPointsAtTheBinary() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "stardive-kit-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try ActKit.install(binary: "/Applications/Stardive's Copy/Stardive", root: root)
        let wrapper = try String(contentsOf: root.appending(path: "bin/stardive"), encoding: .utf8)
        #expect(wrapper.contains(#"exec '/Applications/Stardive'\''s Copy/Stardive' "$@""#))
        let module = try String(contentsOf: root.appending(path: "python/stardive.py"), encoding: .utf8)
        #expect(module.contains("def find_text(text)"))
        let alias = try String(contentsOf: root.appending(path: "python/dive.py"), encoding: .utf8)
        #expect(alias.contains("from stardive import *"))
        let env = ActKit.environment(owner: 42, fake: "/f", actionLog: nil, overlay: "/s.sock")
        #expect(env["STARDIVE_OWNER"] == "42" && env["STARDIVE_FAKE"] == "/f" && env["STARDIVE_OVERLAY"] == "/s.sock")
        #expect(env["PYTHONPATH"] == ActKit.pythonDirectory.path)
    }

    @Test func onlyTheFirstMCPServerUnderClaudeIsTrusted() throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "/bin/sleep 30 & echo $!; /bin/sleep 0.3; /bin/sleep 31 & /bin/cat >/dev/null & wait"]
        let out = Pipe()
        p.standardOutput = out
        p.standardInput = Pipe()
        try p.run()
        defer { for pid in ProcessTree.descendants(of: p.processIdentifier) { kill(pid, SIGKILL) }; p.terminate() }
        let first = pid_t(String(decoding: out.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        for _ in 0..<50 where ProcessTree.descendants(of: p.processIdentifier).count < 3 { Thread.sleep(forTimeInterval: 0.05) }
        let found = ProcessTree.mcpServer(under: p.processIdentifier, executable: "/bin/sleep")
        #expect(first != nil && found == first)
        #expect(ProcessTree.mcpServer(under: p.processIdentifier, executable: "/bin/ls") == nil)
    }

    @Test func theEarliestMatchingExecutableWins() {
        let candidates: [(pid: pid_t, path: String, started: Double)] = [
            (pid: 30, path: "/x/Stardive", started: 5), (pid: 20, path: "/bin/zsh", started: 1), (pid: 40, path: "/x/Stardive", started: 9)]
        #expect(ProcessTree.earliest(candidates, running: "/x/Stardive") == 30)
        #expect(ProcessTree.earliest(candidates, running: "/x/Other") == nil)
        #expect(ProcessTree.earliest([(pid: 7, path: "/private/tmp", started: 1)], running: "/tmp") == 7)
    }

    @Test func stopFindsProcessesOutsideTheGroup() throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "sleep 30 & wait"]
        try p.run()
        defer { p.terminate() }
        var found: [pid_t] = []
        for _ in 0..<50 where found.isEmpty {
            found = ProcessTree.descendants(of: p.processIdentifier)
            Thread.sleep(forTimeInterval: 0.02)
        }
        #expect(found.count == 1)
        for pid in found { kill(pid, SIGKILL) }
    }
}
