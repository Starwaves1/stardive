import Foundation
import Testing
@testable import StardiveCore

struct ConnectorTests {
    static let list = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(path: "Fixtures/claude-mcp-list.txt")
    let t0 = Date(timeIntervalSince1970: 1_000_000)

    func connectors() throws -> [Connector] {
        ConnectorDiscovery.parse(try String(contentsOf: Self.list, encoding: .utf8)).filter { $0.kind == .claudeAI }
    }

    @Test func discoveryFindsClaudeAIConnectors() throws {
        let found = try connectors()
        #expect(found.map(\.name) == ["Claude Docs", "Mapbox", "Wispr Flow", "Spotify", "Consensus", "Google Drive", "Notion", "Gmail"])
        #expect(found[5].id == "claude_ai_Google_Drive")
        #expect(found[5].toolPrefix == "mcp__claude_ai_Google_Drive")
        #expect(ConnectorDiscovery.parse("claude.ai Notion: https://x - ✘ Failed to connect") == [Connector(name: "Notion", available: false)])
        #expect(ConnectorDiscovery.find("notion", in: found)?.name == "Notion")
        #expect(ConnectorDiscovery.find("drive", in: found)?.name == "Google Drive")
        #expect(ConnectorDiscovery.find("claude_ai_Gmail", in: found)?.name == "Gmail")
        #expect(ConnectorDiscovery.find("Google Calendar", in: found) == nil)
    }

    @Test func theListIsCachedForAnHourWithNamesOnly() throws {
        let cache = FileManager.default.temporaryDirectory.appending(path: "stardive-connectors-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: cache) }
        var calls = 0
        let list = { () throws -> String in calls += 1; return try String(contentsOf: Self.list, encoding: .utf8) }
        #expect(ConnectorDiscovery.load(cache: cache, now: t0, list: list).connectors.count == 12)
        #expect(ConnectorDiscovery.load(cache: cache, now: t0 + 3599, list: list).connectors.count == 12)
        #expect(calls == 1)
        _ = ConnectorDiscovery.load(cache: cache, now: t0 + 3601, list: list)
        #expect(calls == 2)
        let stored = try String(contentsOf: cache, encoding: .utf8)
        #expect(!stored.contains("http"))
    }

    @Test func theListIsRefreshedOnlyWhenOldAndOneAtATime() {
        var refresh = ConnectorRefresh()
        let begin = { (now: Date) in refresh.begin(at: now) }
        #expect(begin(t0))
        #expect(!begin(t0 + 5000), "one is under way")
        refresh.finish(.init(connectors: [], failed: false, listed: t0), at: t0 + 1)
        #expect(!begin(t0 + 3599))
        #expect(begin(t0 + 3600))
    }

    @Test func aListReadFromTheCacheIsAsOldAsWhenClaudeMadeIt() throws {
        let cache = FileManager.default.temporaryDirectory.appending(path: "stardive-connectors-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: cache) }
        _ = ConnectorDiscovery.load(cache: cache, now: t0) { "claude.ai Notion: https://x - ✔ Connected" }
        let cached = ConnectorDiscovery.load(cache: cache, now: t0 + 3000) { throw DesktopError("the cache is fresh") }
        var refresh = ConnectorRefresh()
        let first = refresh.begin(at: t0 + 3000)
        #expect(first)
        refresh.finish(cached, at: t0 + 3000)
        let early = refresh.begin(at: t0 + 3599), due = refresh.begin(at: t0 + 3600)
        #expect(!early)
        #expect(due)
    }

    @Test func aFailedListIsTriedAgainAfterAMinute() {
        var refresh = ConnectorRefresh()
        let first = refresh.begin(at: t0)
        #expect(first)
        refresh.finish(.init(connectors: [], failed: true), at: t0 + 20)
        let early = refresh.begin(at: t0 + 79), due = refresh.begin(at: t0 + 80)
        #expect(!early)
        #expect(due)
    }

    func shell(_ script: String) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        return process
    }

    /// Off the test pool's threads, which it would hold while it waits.
    func output(of process: Process, within limit: TimeInterval) async throws -> String {
        try await withCheckedThrowingContinuation { done in
            DispatchQueue.global().async { done.resume(with: Result { try ConnectorDiscovery.output(of: process, within: limit) }) }
        }
    }

    @Test func aListIsReadWholeWhenClaudeAnswersInTime() async throws {
        let text = try await output(of: shell("head -c 300000 /dev/zero | tr '\\0' x; sleep 0.1; echo end"), within: 60)
        #expect(text.count == 300_004)
        #expect(text.hasSuffix("xend\n"))
    }

    /// The child holds the pipe open too, so killing only the shell would leave the read waiting on it.
    @Test func aHungListIsKilledWithItsChildrenAndFails() async throws {
        let pidFile = FileManager.default.temporaryDirectory.appending(path: "stardive-hung-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: pidFile) }
        let process = shell("sleep 300 & echo $! > '\(pidFile.path)'; echo partial; wait")
        let began = Date()
        await #expect(throws: DesktopError.self) { try await output(of: process, within: 2) }
        #expect(Date().timeIntervalSince(began) < 60)
        process.waitUntilExit()
        #expect(process.terminationReason == .uncaughtSignal)
        let child = try #require(pid_t(try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        let gone = Date() + 30
        while kill(child, 0) == 0, Date() < gone { try await Task.sleep(for: .milliseconds(10)) }
        #expect(kill(child, 0) != 0)
    }

    /// Its output is complete, but it never exits.
    @Test func aListThatClosesItsOutputAndHangsFailsToo() async {
        await #expect(throws: DesktopError.self) { try await output(of: shell("exec >&-; sleep 300"), within: 1) }
    }

    @Test func aRequestIsAnsweredOnceOrExpiresAsNo() throws {
        let notion = Connector(name: "Notion")
        var c = Conductor()
        _ = c.heard("find my pricing notes", at: t0)
        c.ask(for: notion, reason: "search your pricing notes", at: t0 + 1)
        let answered = c.answerConnector(.session)
        #expect(answered == ConnectorRequest(connector: notion, reason: "search your pricing notes", asked: t0 + 1))
        #expect(c.pendingConnector == nil)
        let later = c.heard("this session", at: t0 + 6)
        #expect(later == .followUp("this session"))

        c.ask(for: notion, reason: "x", at: t0 + 10)
        let early = c.expireConnector(at: t0 + 69)
        #expect(early == nil)
        let expired = c.expireConnector(at: t0 + 70)
        #expect(expired?.connector == notion)
        #expect(c.pendingConnector == nil)

        c.ask(for: notion, reason: "x", at: t0 + 80)
        let clicked = c.answerConnector(.session)
        #expect(clicked?.connector == notion)
        let again = c.answerConnector(.session)
        #expect(again == nil)
    }

    @Test func theKeepItOfferIsClickOnlyHoldsNothingAndClosesQuietly() {
        let notion = Connector(name: "Notion")
        var c = Conductor()
        _ = c.heard("find my pricing notes", at: t0)
        c.offerKeep(notion, at: t0 + 1)
        #expect(c.pendingConnector == nil)
        let heard = c.heard("no, the other page", at: t0 + 2)
        #expect(heard == .followUp("no, the other page"))
        let early = c.expireKeepOffer(at: t0 + 60)
        #expect(!early)
        let expired = c.expireKeepOffer(at: t0 + 61)
        #expect(expired)
        let afterwards = c.click(.always)
        #expect(afterwards == .none)

        c.offerKeep(notion, at: t0 + 70)
        let kept = c.click(.always)
        #expect(kept == .keep(notion))
        #expect(c.keepOffer == nil)
        c.offerKeep(notion, at: t0 + 80)
        let dismissed = c.click(.no)
        #expect(dismissed == .dismissKeep)

        c.offerKeep(notion, at: t0 + 90)
        let gmail = Connector(name: "Gmail")
        c.ask(for: gmail, reason: "x", at: t0 + 91)
        #expect(c.keepOffer == nil)
        let answered = c.click(.once)
        #expect(answered == .request(ConnectorRequest(connector: gmail, reason: "x", asked: t0 + 91), .once))

        c.offerKeep(notion, at: t0 + 100)
        c.stopped(pointer: .zero, at: t0 + 101)
        #expect(c.keepOffer == nil)
    }

    @Test func stopEndCallAndAnEndedSessionDropAWaitingRequest() {
        let notion = Connector(name: "Notion")
        let t0 = Date(timeIntervalSince1970: 0)
        var stopped = Conductor()
        _ = stopped.heard("find notes", at: t0)
        stopped.ask(for: notion, reason: "x", at: t0)
        stopped.stopped(pointer: .zero, at: t0 + 1)
        #expect(stopped.pendingConnector == nil)
        let next = stopped.heard("always use the work account", at: t0 + 2)
        #expect(next == .startNew("always use the work account"))

        var call = Conductor()
        call.startCall()
        _ = call.heard("find notes", at: t0)
        call.ask(for: notion, reason: "x", at: t0)
        _ = call.endCall()
        #expect(call.pendingConnector == nil)

        var crashed = Conductor()
        _ = crashed.heard("find notes", at: t0)
        crashed.ask(for: notion, reason: "x", at: t0)
        crashed.sessionExited()
        #expect(crashed.pendingConnector == nil)
    }

    @Test func grantedConnectorsLoadAndTheRestStayHidden() throws {
        let all = try connectors()
        let strict = ClaudeCommand.arguments(mcpExecutable: "/x", mcpArguments: [])
        #expect(strict.contains("--strict-mcp-config"))
        #expect(!strict.contains("--disallowedTools"))
        let notion = all.filter { $0.name == "Notion" }
        let args = ClaudeCommand.arguments(mcpExecutable: "/x", mcpArguments: [], connectors: notion, hiddenConnectors: all.filter { $0.name != "Notion" })
        #expect(!args.contains("--strict-mcp-config"))
        let allowed = args[args.firstIndex(of: "--allowedTools")! + 1]
        #expect(allowed == "mcp__stardive,Bash,WebSearch,mcp__claude_ai_Notion")
        let hidden = args[args.firstIndex(of: "--disallowedTools")! + 1].split(separator: ",")
        #expect(hidden.count == 7)
        #expect(args[args.firstIndex(of: "--setting-sources")! + 1] == "project")
        #expect(hidden.contains("mcp__claude_ai_Gmail"))
        #expect(!hidden.contains("mcp__claude_ai_Notion"))
        #expect(args.joined().contains("call request_connector"))
    }

    @Test func alwaysGrantsRoundTripInSettings() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "stardive-settings-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = SettingsFile(url: dir.appending(path: "settings.json"))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(#"{"connectors": {"always": ["claude_ai_Gmail"], "future": 1}}"#.utf8).write(to: file.url)
        var s = file.load(legacy: dir.appending(path: "none")).settings
        #expect(s.connectorsAlways == ["claude_ai_Gmail"])
        s.connectorsAlways.append("claude_ai_Notion")
        try file.save(s)
        #expect(file.load(legacy: dir.appending(path: "none")).settings.connectorsAlways == ["claude_ai_Gmail", "claude_ai_Notion"])
        let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: file.url)) as? [String: Any]
        #expect((raw?["connectors"] as? [String: Any])?["future"] as? Int == 1)
    }

    @Test func connectorCallsShowAsSteps() {
        #expect(StepSummary.describe("mcp__claude_ai_Notion__notion-search", ["query": "pricing"]) == "Notion: search 'pricing'")
        #expect(StepSummary.describe("mcp__claude_ai_Gmail__search_threads", ["query": "invoice from acme"]) == "Gmail: search threads 'invoice from acme'")
        #expect(StepSummary.describe("mcp__claude_ai_Google_Drive__list_recent_files", [:]) == "Google Drive: list recent files")
        #expect(StepSummary.describe("mcp__stardive__request_connector", ["name": "Notion"]) == "asked for Notion")
    }

    @Test func theRequestToolPassesTheAppsAnswerBack() async {
        let tools = StardiveTools(desktop: RecordingDesktop(), overlay: RecordingOverlay(), seen: .testing, memory: nil, log: { _ in })
        let out = await tools.call("request_connector", ["name": "Notion", "reason": "search your notes"])
        #expect(out.isError)
        #expect(out.content.first?["text"]?.string == "Error: connectors aren't available here")
        #expect(await tools.call("request_connector", ["name": "Notion"]).isError)
        #expect(!out.content.contains { $0["type"] == "image" })
    }
}

struct CatalogTests {
    static let mixed = """
    Checking MCP server health…

    claude.ai Notion: https://example.invalid/mcp - ✔ Connected
    claude.ai Google Calendar: https://example.invalid/mcp - ✘ Failed to connect
    plugin:playwright:playwright: npx @playwright/mcp@latest - ✔ Connected
    plugin:discord:discord: bun run --cwd /path/redacted start - ✘ Failed to connect — CONNECTION_CLOSED: Connection closed
    context7: npx -y @upstash/context7-mcp - ✔ Connected
    homelab: /path/redacted/homelab-mcp - ⏸ Pending approval
    """

    @Test func everySourceIsFoundWithItsStatus() {
        let found = ConnectorDiscovery.parse(Self.mixed)
        #expect(found.map(\.name) == ["Notion", "Google Calendar", "playwright", "discord", "context7", "homelab"])
        #expect(found.map(\.kind) == [.claudeAI, .claudeAI, .plugin, .plugin, .server, .server])
        #expect(found.map(\.available) == [true, false, true, false, true, false])
        #expect(found[2].id == "plugin_playwright_playwright")
        #expect(found[4].id == "context7")
        #expect(!found[2].isClaudeAI && found[0].isClaudeAI)
    }

    @Test func theCatalogListsEverythingPlusClaudeCode() {
        let found = ConnectorDiscovery.Found(connectors: ConnectorDiscovery.parse(Self.mixed), failed: false)
        let text = ConnectorCatalog.text(found, always: ["claude_ai_Notion"], tools: [])
        #expect(text.contains("- Notion (claude.ai) — granted always — notes, docs and databases: search, read, write pages"))
        #expect(text.contains("- Google Calendar (claude.ai) — unavailable (failing) —"))
        #expect(text.contains("- playwright (plugin) — available — drive a headless browser"))
        #expect(text.contains("- context7 (the user's MCP server) — available —"))
        #expect(text.contains("- homelab (the user's MCP server) — unavailable (failing)"))
        #expect(text.contains("- Claude Code (agent) — available — full agent"))
        #expect(text.split(separator: "\n").count == 7)
        let prompt = ClaudeCommand.arguments(mcpExecutable: "/x", mcpArguments: [], catalog: text).joined()
        #expect(prompt.contains("Connectors the user has (ask with request_connector"))
    }

    @Test func goodForLinesComeFromToolNamesWhenUnknown() {
        let context7 = Connector(name: "context7", kind: .server)
        let tools = ["mcp__context7__resolve-library-id", "mcp__context7__get-library-docs", "mcp__stardive__click"]
        #expect(ConnectorCatalog.goodFor(context7, tools: tools) == "resolve library id, get library docs")
        let wordy = (0..<8).map { "mcp__context7__do_some_thing_\($0)" }
        #expect(ConnectorCatalog.goodFor(context7, tools: wordy).split(separator: " ").count <= 10)
        #expect(ConnectorCatalog.goodFor(Connector(name: "x", kind: .plugin, plugin: "y"), tools: []) == "tools from the y plugin")
    }

    @Test func theCatalogIsCappedAndSaysWhenDiscoveryFailed() {
        let many = (0..<200).map { Connector(name: "server\($0)", kind: .server) }
        let text = ConnectorCatalog.text(.init(connectors: many, failed: false), always: [], tools: [])
        #expect(text.count <= ConnectorCatalog.limit)
        #expect(text.hasSuffix("- … more; ask for one by name\n"))
        #expect(ConnectorCatalog.text(.init(connectors: [], failed: true), always: [], tools: []).contains("Couldn't list the user's connectors"))
        let failing = ConnectorDiscovery.load(cache: FileManager.default.temporaryDirectory.appending(path: "stardive-c-\(UUID().uuidString)"), list: { throw DesktopError("no claude") })
        #expect(failing.failed)
    }

}

struct ServerResolverTests {
    let temporary = TemporaryPath()
    var home: URL { temporary.url }

    func write(_ path: String, _ json: String) throws {
        let url = home.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(json.utf8).write(to: url)
    }

    func fixture() throws -> ServerResolver {
        let cache = home.appending(path: ".claude/plugins/cache/playwright").path
        try write(".claude.json", #"""
        {"mcpServers": {"context7": {"type": "stdio", "command": "npx", "args": ["-y", "@upstash/context7-mcp"], "env": {"API_KEY": "FAKE-not-a-secret"}}},
         "projects": {"/Users/x/code": {"mcpServers": {"linear": {"type": "http", "url": "https://example.invalid/mcp", "headers": {"Authorization": "Bearer FAKE"}}}}}}
        """#)
        try write(".claude/plugins/installed_plugins.json", #"{"version": 2, "plugins": {"playwright@directory": [{"installPath": "\#(cache)"}]}}"#)
        try write(".claude/plugins/cache/playwright/.mcp.json", #"{"playwright": {"command": "npx", "args": ["@playwright/mcp@latest", "--dir", "${CLAUDE_PLUGIN_ROOT}/data"]}}"#)
        try write(".claude/plugins/synced/group1/browser-use~g2/.mcp.json", #"{"mcpServers": {"browser-use": {"command": "uvx", "args": ["browser-use@latest", "--cli-mcp"]}}}"#)
        return ServerResolver(home: home)
    }

    @Test func aStdioServerIsCopiedAsItIs() throws {
        let def = try fixture().definition(for: Connector(name: "context7", kind: .server))
        #expect(def?["command"] == "npx")
        #expect(def?["env"]?["API_KEY"] == "FAKE-not-a-secret")
    }

    @Test func anHTTPServerKeepsItsHeaders() throws {
        let def = try fixture().definition(for: Connector(name: "linear", kind: .server))
        #expect(def?["url"] == "https://example.invalid/mcp")
        #expect(def?["headers"]?["Authorization"] == "Bearer FAKE")
    }

    @Test func ardiaIsOfferedOnceWhenItsCLIIsInstalled() throws {
        let resolver = try fixture()
        let notion = ConnectorDiscovery.Found(connectors: [Connector(name: "Notion")], failed: false)
        #expect(resolver.addingLocalServers(to: notion) == notion)

        try write(".local/bin/ardia", "#!/bin/sh\n")
        let cli = home.appending(path: ".local/bin/ardia").path
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli)
        let found = resolver.addingLocalServers(to: notion)
        #expect(found.connectors.map(\.id) == ["claude_ai_Notion", "ardia"])
        #expect(resolver.addingLocalServers(to: found) == found)
        let def = resolver.definition(for: try #require(found.connectors.last))
        #expect(def?["command"] == .string(cli))
        #expect(def?["args"] == ["--session", "stardive", "mcp"])

        let failed = ConnectorDiscovery.Found(connectors: [], failed: true)
        #expect(resolver.addingLocalServers(to: failed) == failed)
    }

    @Test func hisOwnArdiaEntryWins() throws {
        try write(".local/bin/ardia", "#!/bin/sh\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: home.appending(path: ".local/bin/ardia").path)
        try write(".claude.json", #"{"mcpServers": {"ardia": {"command": "/opt/ardia", "args": ["mcp"]}}}"#)
        #expect(ServerResolver(home: home).definition(for: Connector(name: "ardia", kind: .server))?["command"] == "/opt/ardia")
    }

    @Test func pluginServersComeFromTheirPluginWithItsRootFilledIn() throws {
        let resolver = try fixture()
        let playwright = resolver.definition(for: Connector(name: "playwright", kind: .plugin, plugin: "playwright"))
        #expect(playwright?["args"]?.array?.last == .string(home.appending(path: ".claude/plugins/cache/playwright").path + "/data"))
        let browser = resolver.definition(for: Connector(name: "browser-use", kind: .plugin, plugin: "browser-use"))
        #expect(browser?["command"] == "uvx")
    }

    @Test func unknownServersCantLoadAndTheCatalogSaysSo() throws {
        let resolver = try fixture()
        let ghost = Connector(name: "ghost", kind: .server)
        #expect(resolver.definition(for: ghost) == nil)
        #expect(resolver.definition(for: Connector(name: "Notion")) == nil)
        let text = ConnectorCatalog.text(.init(connectors: [ghost], failed: false), always: [], tools: [], unloadable: [ghost.id])
        #expect(text.contains("- ghost (the user's MCP server) — can't load in Stardive"))
    }

    @Test func grantedServersAreDeclaredAndStrictModeStays() throws {
        let resolver = try fixture()
        let playwright = Connector(name: "playwright", kind: .plugin, plugin: "playwright")
        let def = try #require(resolver.definition(for: playwright))
        let args = ClaudeCommand.arguments(mcpExecutable: "/x", mcpArguments: [], connectors: [playwright],
                                           hiddenConnectors: [Connector(name: "Notion")], servers: [playwright.id: def])
        #expect(args.contains("--strict-mcp-config"))
        #expect(!args.contains("--disallowedTools"))
        #expect(args[args.firstIndex(of: "--setting-sources")! + 1] == "project")
        #expect(args[args.firstIndex(of: "--allowedTools")! + 1].hasSuffix(",mcp__plugin_playwright_playwright"))
        let config = try JSONDecoder().decode(JSONValue.self, from: Data(args[args.firstIndex(of: "--mcp-config")! + 1].utf8))
        #expect(config["mcpServers"]?.object?.keys.sorted() == ["plugin_playwright_playwright", "stardive"])
        #expect(config["mcpServers"]?["stardive"]?["command"] == "/x")
    }

    @Test func withAClaudeAIConnectorToo() throws {
        let resolver = try fixture()
        let context7 = Connector(name: "context7", kind: .server)
        let notion = Connector(name: "Notion")
        let args = ClaudeCommand.arguments(mcpExecutable: "/x", mcpArguments: [], connectors: [notion, context7],
                                           hiddenConnectors: [Connector(name: "Gmail"), Connector(name: "playwright", kind: .plugin, plugin: "playwright")],
                                           servers: [context7.id: resolver.definition(for: context7)!])
        #expect(!args.contains("--strict-mcp-config"))
        #expect(args[args.firstIndex(of: "--disallowedTools")! + 1] == "mcp__claude_ai_Gmail")
        #expect(args[args.firstIndex(of: "--setting-sources")! + 1] == "project")
    }
}

struct SpokenStopWhileAskingTests {
    @Test func stopAndHangUpSkipTheClassifierButAPlainNoAnswers() {
        var c = Conductor()
        c.ask(for: Connector(name: "Notion"), reason: "x", at: Date(timeIntervalSince1970: 0))
        #expect(c.skipsApproval("stop"))
        #expect(c.skipsApproval("stop it please"))
        #expect(c.skipsApproval("no stop"))
        #expect(!c.skipsApproval("no"))
        #expect(!c.skipsApproval("nope"))
        #expect(!c.skipsApproval("this session"))
        #expect(!c.skipsApproval("end call"))
        c.startCall()
        #expect(c.skipsApproval("end call"))
        #expect(c.skipsApproval("hang up"))
    }
}
