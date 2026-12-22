import Foundation
import Testing
@testable import StardiveCore

struct ClaudeCodeTests {
    @Test func scopesLapseAtTheRightTime() {
        var g = Grants()
        g.grant("claude_code", .once)
        g.grant("claude_ai_Notion", .session)
        g.grant("claude_ai_Gmail", .no)
        #expect(g.allows("claude_code", always: []))
        #expect(g.scope(of: "claude_code", always: []) == .once)
        #expect(!g.allows("claude_ai_Gmail", always: []))
        #expect(g.allows("claude_ai_Gmail", always: ["claude_ai_Gmail"]))
        g.taskEnded()
        #expect(!g.allows("claude_code", always: []))
        #expect(g.allows("claude_ai_Notion", always: []))
        g.callEnded()
        #expect(!g.allows("claude_ai_Notion", always: []))
        g.grant("claude_code", .session)
        g.revoke("claude_code")
        #expect(!g.allows("claude_code", always: []))
    }

    @Test func onceIsAnAnswerToo() {
        #expect(Connector.claudeCode.id == "claude_code")
        #expect(Connector(name: "Notion").id == "claude_ai_Notion")
    }

    @Test func itRunsUnmodifiedClaudeWithHisOwnSetup() {
        let args = ClaudeCodeTask.arguments(model: "opus")
        for forbidden in ["--strict-mcp-config", "--bare", "--dangerously-skip-permissions", "--permission-mode", "--setting-sources",
                          "--tools", "--allowedTools", "--system-prompt", "--mcp-config"] {
            #expect(!args.contains(forbidden), "\(forbidden)")
        }
        #expect(args[args.firstIndex(of: "--model")! + 1] == "opus")
        #expect(args.contains("--output-format") && args.contains("stream-json"))
        let env = ClaudeCodeTask.environment(from: ["ANTHROPIC_API_KEY": "k", "CLAUDE_CODE_DISABLE_CLAUDE_MDS": "1", "HOME": "/Users/g", "PATH": "/usr/bin"])
        #expect(env["ANTHROPIC_API_KEY"] == nil)
        #expect(env["CLAUDE_CODE_DISABLE_CLAUDE_MDS"] == "1")
        #expect(ClaudeCodeTask.environment(from: ["HOME": "/Users/g"])["CLAUDE_CODE_DISABLE_CLAUDE_MDS"] == nil)
    }

    @Test func fastModeIsASettingOnOpus() throws {
        func settings(_ args: [String]) throws -> JSONValue {
            try JSONDecoder().decode(JSONValue.self, from: Data(args[args.firstIndex(of: "--settings")! + 1].utf8))
        }
        let fastBare = ClaudeCommand.arguments(mcpExecutable: "/x", mcpArguments: [], model: "opus", fastMode: true, scripts: false)
        #expect(fastBare[fastBare.firstIndex(of: "--model")! + 1] == "opus")
        #expect(try settings(fastBare) == .object(["fastMode": .bool(true)]))

        let fastScripts = ClaudeCommand.arguments(mcpExecutable: "/x", mcpArguments: [], model: "opus", fastMode: true, scripts: true, socket: "/tmp/s.sock")
        var withoutFast = try settings(fastScripts).object ?? [:]
        #expect(withoutFast.removeValue(forKey: "fastMode") == .bool(true))
        #expect(JSONValue.object(withoutFast) == ClaudeCommand.scriptSettings(socket: "/tmp/s.sock"))

        for scripts in [false, true] {
            let normal = ClaudeCommand.arguments(mcpExecutable: "/x", mcpArguments: [], model: "opus", scripts: scripts)
            #expect(!normal[normal.firstIndex(of: "--settings")! + 1].contains("fastMode"))
        }

        #expect(!ClaudeCodeTask.arguments(model: "opus").contains("--settings"))
        let subtask = ClaudeCodeTask.arguments(model: "opus", fastMode: true)
        #expect(try settings(subtask) == .object(["fastMode": .bool(true)]))
    }

    @Test func itWorksInHisWorkspaceUnlessHeNamesAnotherFolder() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        #expect(ClaudeCodeTask.directory(nil, heard: []).path.hasSuffix("/Documents"))
        #expect(ClaudeCodeTask.directory("", heard: ["anything"]).path.hasSuffix("/Documents"))
        #expect(ClaudeCodeTask.directory("~/Documents/dive", heard: ["open the web page it says"]) == ClaudeCodeTask.defaultDirectory)
        #expect(ClaudeCodeTask.directory("~/code/.git", heard: ["fix the build in code"]) == ClaudeCodeTask.defaultDirectory)
        #expect(ClaudeCodeTask.directory("~/code", heard: ["play jazz", "fix the build in my code folder"]).path == home.appending(path: "code").path)
        #expect(ClaudeCodeTask.directory("~/Documents/sky-edge", heard: ["check the Sky Edge repo"]).path == home.appending(path: "Documents/sky-edge").path)
        #expect(ClaudeCodeTask.directory("/tmp/x", heard: ["use x"]).path == "/tmp/x")
        #expect(ClaudeCodeTask.directory("~/codex", heard: ["fix the code"]) == ClaudeCodeTask.defaultDirectory)
        #expect(ClaudeCodeTask.shown(home.appending(path: "Documents")) == "~/Documents")
    }

    @Test func longResultsAreCutForClaudeButKeptWhole() {
        #expect(ClaudeCodeTask.trim("short") == "short")
        let long = String(repeating: "x", count: 20_000)
        let cut = ClaudeCodeTask.trim(long)
        #expect(cut.count < 8_100)
        #expect(cut.hasSuffix("the full result is in Stardive's history)"))
    }

    @Test func oneAtATime() {
        #expect(ClaudeCodeTask.busy(running: false, asking: false) == nil)
        #expect(ClaudeCodeTask.busy(running: true, asking: false) != nil)
        #expect(ClaudeCodeTask.busy(running: false, asking: true) != nil)
    }

    @Test func subtaskStepsReadLikeWhatItDoes() {
        #expect(StepSummary.claudeCode("Edit", ["file_path": "/Users/g/notes.md"]) == "Claude Code: editing notes.md")
        #expect(StepSummary.claudeCode("Bash", ["command": "ls -la"]) == "Claude Code: running ls -la")
        #expect(StepSummary.claudeCode("WebSearch", ["query": "best usb c charger"]) == "Claude Code: searching the web for 'best usb c charger'")
        #expect(StepSummary.claudeCode("mcp__claude_ai_Notion__notion-search", ["query": "q"]) == "Claude Code: Notion: search 'q'")
    }

    /// Stop kills the agent's whole tree, including a child that moved to its own process group.
    @Test func stoppingKillsTheWholeTree() async throws {
        let script = #"perl -e 'setpgrp(0,0); exec "sleep", "30"' & sleep 30"#
        let session = AgentSession(command: AgentSession.Command(executable: "/bin/sh", arguments: ["-c", script],
                                                                 environment: ProcessInfo.processInfo.environment, workingDirectory: "/tmp"),
                                   onEvent: { _ in }, onExit: { _ in })
        try session.start()
        var tree: [pid_t] = []
        for _ in 0..<100 where tree.count < 2 {
            try await Task.sleep(for: .milliseconds(20))
            tree = ProcessTree.descendants(of: session.pid)
        }
        #expect(tree.count >= 2)
        session.stop()
        try await Task.sleep(for: .milliseconds(200))
        #expect(tree.allSatisfy { kill($0, 0) != 0 || isZombie($0) })
    }

    func isZombie(_ pid: pid_t) -> Bool {
        var info = proc_bsdinfo()
        let size = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size))
        return size > 0 && info.pbi_status == SZOMB
    }
}

struct GrantLifetimeTests {
    let t0 = Date(timeIntervalSince1970: 1_000_000)

    @Test func onceSurvivesAMidTaskQuestionAndEndsWithTheTask() {
        var c = Conductor(lifecycle: TaskLifecycle(replyWindow: 60))
        _ = c.heard("tidy my notes", at: t0)
        c.grants.grant("claude_ai_Notion", .once)
        _ = c.finished("Which notebook?", pointer: .zero, at: t0 + 2)
        #expect(c.grants.allows("claude_ai_Notion", always: []))
        _ = c.heard("the work one", at: t0 + 5)
        #expect(c.grants.allows("claude_ai_Notion", always: []))
        _ = c.finished("Done.", pointer: .zero, at: t0 + 9)
        let expired = c.expireIfQuiet(at: t0 + 70)
        #expect(expired)
        #expect(!c.grants.allows("claude_ai_Notion", always: []))
    }

    @Test func thisSessionOutlivesTheTaskUntilTheCallEndsOrFourIdleHours() {
        var c = Conductor(lifecycle: TaskLifecycle(replyWindow: 60))
        _ = c.heard("tidy my notes", at: t0)
        c.grants.grant("claude_ai_Notion", .session)
        c.grants.grant("claude_code", .once)
        _ = c.finished("Done.", pointer: .zero, at: t0 + 2)
        _ = c.expireIfQuiet(at: t0 + 70)
        #expect(!c.grants.allows("claude_code", always: []))
        #expect(c.grants.allows("claude_ai_Notion", always: []))
        c.stopped(pointer: .zero, at: t0 + 80)
        #expect(c.grants.allows("claude_ai_Notion", always: []))

        _ = c.heard("find the pricing page", at: t0 + 3 * 3600)
        _ = c.finished("Found it.", pointer: .zero, at: t0 + 3 * 3600 + 5)
        _ = c.expireIfQuiet(at: t0 + 3 * 3600 + 4 * 3600 - 1)
        #expect(c.grants.allows("claude_ai_Notion", always: []))
        _ = c.expireIfQuiet(at: t0 + 3 * 3600 + 4 * 3600 + 5)
        #expect(!c.grants.allows("claude_ai_Notion", always: []))

        c.grants.grant("claude_ai_Notion", .session)
        _ = c.heard("after a long nap", at: t0 + 20 * 3600)
        #expect(c.grants.allows("claude_ai_Notion", always: []))
        _ = c.heard("much later", at: t0 + 25 * 3600)
        #expect(!c.grants.allows("claude_ai_Notion", always: []))

        var call = Conductor()
        call.startCall()
        _ = call.heard("open notion", at: t0)
        call.grants.grant("claude_ai_Notion", .session)
        _ = call.endCall()
        #expect(!call.grants.allows("claude_ai_Notion", always: []))
    }

    @Test func aQuietSessionTakesItsWaitingRequestsWithIt() {
        var c = Conductor(lifecycle: TaskLifecycle(replyWindow: 60))
        _ = c.heard("tidy my notes", at: t0)
        _ = c.finished("Which notebook?", pointer: .zero, at: t0 + 2)
        c.ask(for: .claudeCode, reason: "edit notes.md", at: t0 + 3)
        let expired = c.expireIfQuiet(at: t0 + 70)
        #expect(expired)
        #expect(c.pendingConnector == nil)

        _ = c.heard("tidy my notes", at: t0 + 100)
        c.offerKeep(Connector(name: "Notion"), at: t0 + 101)
        c.sessionExited()
        #expect(c.keepOffer == nil)
    }

    @Test func theFoldTimeoutPathEndsThemOnlyWhenTheTaskEnds() {
        var c = Conductor(lifecycle: TaskLifecycle(replyWindow: 60))
        _ = c.heard("save the file", at: t0)
        _ = c.heard("call it hi", at: t0 + 1)
        c.grants.grant("claude_code", .once)
        _ = c.finished("Saved as hi.", pointer: .zero, at: t0 + 2)
        _ = c.expireIfQuiet(at: t0 + 8)
        #expect(c.grants.allows("claude_code", always: []))
        c.stopped(pointer: .zero, at: t0 + 9)
        #expect(!c.grants.allows("claude_code", always: []))
    }
}
