import Foundation
import Testing
@testable import StardiveCore

struct DiveMigrationTests {
    func makeHome() throws -> URL {
        let home = testTemp.appending(path: "stardive-migrate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return home
    }

    func write(_ text: String, _ path: String, in home: URL) throws {
        let url = home.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    func read(_ path: String, in home: URL) -> String? { try? String(contentsOf: home.appending(path: path), encoding: .utf8) }

    @Test func movesEverythingOnceAndASecondRunDoesNothing() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let old = ".local/share/dive"
        try write(#"{"version":1}"#, "\(old)/settings.json", in: home)
        try write("likes jazz", "\(old)/memory/music.md", in: home)
        try write("notes", "\(old)/memory/sub/deep.md", in: home)
        try write("{}\n", "\(old)/usage.jsonl", in: home)
        try write("draft", "\(old)/scratch/act/fake-frame", in: home)
        try write("log line\n", "\(old)/dive.log", in: home)
        try write("voice_engine = apple\n", ".config/dive/config.toml", in: home)
        try write("cache", "\(old)/connectors-v2.json", in: home)

        let first = DiveMigration.run(home: home)
        #expect(first.count == 6 && first.allSatisfy { $0.hasPrefix("moved") })
        let new = ".local/share/stardive"
        #expect(read("\(new)/settings.json", in: home) == #"{"version":1}"#)
        #expect(read("\(new)/memory/music.md", in: home) == "likes jazz")
        #expect(read("\(new)/memory/sub/deep.md", in: home) == "notes")
        #expect(read("\(new)/usage.jsonl", in: home) == "{}\n")
        #expect(read("\(new)/scratch/act/fake-frame", in: home) == "draft")
        #expect(read("\(new)/stardive.log", in: home) == "log line\n")
        #expect(read(".config/stardive/config.toml", in: home) == "voice_engine = apple\n")
        #expect(read("\(old)/settings.json", in: home) == nil)
        #expect(read("\(old)/connectors-v2.json", in: home) == "cache")

        #expect(DiveMigration.run(home: home).isEmpty)
        #expect(read("\(new)/memory/music.md", in: home) == "likes jazz")
        #expect(read("\(new)/settings.json", in: home) == #"{"version":1}"#)
    }

    @Test func neverOverwritesWhenBothExist() throws {
        let home = try makeHome()
        defer { try? FileManager.default.removeItem(at: home) }
        try write("old", ".local/share/dive/settings.json", in: home)
        try write("new", ".local/share/stardive/settings.json", in: home)
        try write("old memory", ".local/share/dive/memory/a.md", in: home)

        let report = DiveMigration.run(home: home)
        #expect(report.contains("kept ~/.local/share/dive/settings.json: ~/.local/share/stardive/settings.json already exists"))
        #expect(report.contains("moved ~/.local/share/dive/memory to ~/.local/share/stardive/memory"))
        #expect(read(".local/share/stardive/settings.json", in: home) == "new")
        #expect(read(".local/share/dive/settings.json", in: home) == "old")
        #expect(DiveMigration.run(home: home) == ["kept ~/.local/share/dive/settings.json: ~/.local/share/stardive/settings.json already exists"])
    }
}
