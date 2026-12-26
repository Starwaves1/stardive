import Foundation
import Testing
@testable import StardiveCore

struct RunFilesTests {
    let files = RunFiles(directory: testTemp.appending(path: "stardive-run-\(UUID().uuidString)"))

    func mode(_ url: URL) throws -> Int? {
        try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    }

    @Test func theArgvCarriesPathsNotJSON() throws {
        let argv = ClaudeCommand.arguments(mcpExecutable: "/x", mcpArguments: [], servers: ["context7": .object(["env": .object(["API_KEY": "FAKE"])])])
        let (out, written) = try files.externalize(argv)
        #expect(written.count == 2)
        let mcp = out[out.firstIndex(of: "--mcp-config")! + 1]
        let settings = out[out.firstIndex(of: "--settings")! + 1]
        #expect(mcp.hasPrefix(files.directory.path) && mcp.hasSuffix("-mcp.json"))
        #expect(settings.hasPrefix(files.directory.path) && settings.hasSuffix("-settings.json"))
        #expect(!out.joined().contains("FAKE"))
        #expect(!out.joined().contains("mcpServers"))
        #expect(try String(contentsOfFile: mcp, encoding: .utf8) == argv[argv.firstIndex(of: "--mcp-config")! + 1])
        #expect(try mode(URL(fileURLWithPath: mcp)) == 0o600)
        #expect(try mode(files.directory) == 0o700)
        #expect(out.count == argv.count)
    }

    @Test func theFilesGoWhenTheSessionEnds() async throws {
        let (_, written) = try files.externalize(["--mcp-config", "{}", "--settings", "{}"])
        let ended = LockedFlag(false)
        let session = AgentSession(command: AgentSession.Command(executable: "/bin/sh", arguments: ["-c", "exit 0"],
                                                                 environment: [:], workingDirectory: "/tmp"),
                                   onEvent: { _ in }, onExit: SessionFactory.cleaningUp(written, with: files) { _ in ended.value = true })
        try session.start()
        for _ in 0..<100 where !ended.value { try await Task.sleep(for: .milliseconds(20)) }
        #expect(ended.value)
        #expect(written.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
    }

    @Test func aSweepClearsLeftovers() throws {
        _ = try files.externalize(["--settings", "{}"])
        files.sweep()
        #expect(try FileManager.default.contentsOfDirectory(atPath: files.directory.path).isEmpty)
    }
}
