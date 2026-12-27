import Foundation
import Testing
@testable import StardiveCore

struct TranscriptPrunerTests {
    /// A throwaway ~/.claude/projects holding Stardive's folder.
    struct Projects {
        let root = FileManager.default.temporaryDirectory.appending(path: "stardive-prune-\(UUID().uuidString)")
        let now = Date()
        var pruner: TranscriptPruner { TranscriptPruner(projects: root.appending(path: "projects"), workingDirectory: URL(fileURLWithPath: "/Users/g/.local/share/stardive/scratch")) }
        var folder: URL { root.appending(path: "projects/-Users-g--local-share-stardive-scratch") }

        init() throws { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }

        func remove() { try? FileManager.default.removeItem(at: root) }

        func age(_ url: URL, _ minutes: Double) throws {
            try FileManager.default.setAttributes([.modificationDate: now - minutes * 60], ofItemAtPath: url.path)
        }

        func write(_ url: URL, bytes: Int = 1000, minutesOld: Double) throws {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(count: bytes).write(to: url)
            try age(url, minutesOld)
        }

        /// A transcript, and with `extras` its folder holding one tool result, all last changed `minutesOld` ago.
        @discardableResult
        func session(minutesOld: Double, extras: Bool = false) throws -> String {
            let id = UUID().uuidString.lowercased()
            try write(folder.appending(path: "\(id).jsonl"), minutesOld: minutesOld)
            if extras {
                try write(folder.appending(path: "\(id)/tool-results/a.jpg"), bytes: 500, minutesOld: minutesOld)
                for dir in ["\(id)/tool-results", id] { try age(folder.appending(path: dir), minutesOld) }
            }
            return id
        }

        func has(_ name: String) -> Bool { (try? FileManager.default.attributesOfItem(atPath: folder.appending(path: name).path)) != nil }
        func prune(protecting id: String? = nil) -> TranscriptPruner.Report { pruner.prune(protecting: id, now: now) }
    }

    @Test func onlyStardivesOwnFolderIsTheTarget() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        #expect(TranscriptPruner().directory.deletingLastPathComponent().path == home.appending(path: ".claude/projects").path)
        #expect(TranscriptPruner().directory.lastPathComponent.hasSuffix("--local-share-stardive-scratch"))
        #expect(TranscriptPruner().retention == 3600)
        #expect(TranscriptPruner().retention > TaskLifecycle().replyWindow)
        #expect(TranscriptPruner.projectName(for: "/Users/g.x_y/é/A1 b") == "-Users-g-x-y---A1-b")
    }

    @Test func oldSessionsGoWithTheirFoldersAndRecentOnesStay() throws {
        let projects = try Projects()
        defer { projects.remove() }
        let old = try projects.session(minutesOld: 61, extras: true)
        let bare = try projects.session(minutesOld: 6000)
        let recent = try projects.session(minutesOld: 59, extras: true)
        let report = projects.prune()
        #expect(report == .init(files: 3, bytes: 2500, failures: 0))
        #expect(!projects.has("\(old).jsonl") && !projects.has(old) && !projects.has("\(bare).jsonl"))
        #expect(projects.has("\(recent).jsonl") && projects.has("\(recent)/tool-results/a.jpg"))
        #expect(projects.prune() == .init())
    }

    @Test func theResumableSessionStaysHoweverOld() throws {
        let projects = try Projects()
        defer { projects.remove() }
        let current = try projects.session(minutesOld: 6000, extras: true)
        let other = try projects.session(minutesOld: 6000)
        #expect(projects.prune(protecting: current.uppercased()).files == 1)
        #expect(projects.has("\(current).jsonl") && projects.has("\(current)/tool-results/a.jpg"))
        #expect(!projects.has("\(other).jsonl"))
    }

    @Test func aSessionWhoseFolderJustChangedStays() throws {
        let projects = try Projects()
        defer { projects.remove() }
        let id = try projects.session(minutesOld: 6000, extras: true)
        try projects.age(projects.folder.appending(path: "\(id)/tool-results/a.jpg"), 1)
        #expect(projects.prune() == .init())
        #expect(projects.has("\(id).jsonl") && projects.has("\(id)/tool-results/a.jpg"))
    }

    @Test func anythingUnrecognisedAndEveryOtherProjectStays() throws {
        let projects = try Projects()
        defer { projects.remove() }
        let orphan = UUID().uuidString.lowercased()
        let kept = ["notes.txt", "notes.jsonl", "agent-abc.jsonl", "memory/MEMORY.md", "\(UUID().uuidString).json", "\(orphan)/tool-results/a.jpg"]
        for name in kept { try projects.write(projects.folder.appending(path: name), minutesOld: 6000) }
        let other = projects.root.appending(path: "projects/-Users-g-stardive/\(UUID().uuidString).jsonl")
        try projects.write(other, minutesOld: 6000)
        let folderNamedLikeATranscript = "\(UUID().uuidString).jsonl"
        try projects.write(projects.folder.appending(path: "\(folderNamedLikeATranscript)/x"), minutesOld: 6000)
        try projects.age(projects.folder.appending(path: folderNamedLikeATranscript), 6000)
        #expect(projects.prune() == .init())
        for name in kept + [folderNamedLikeATranscript] { #expect(projects.has(name), "\(name)") }
        #expect(FileManager.default.fileExists(atPath: other.path))
    }

    @Test func symlinksAreNeverFollowed() throws {
        let projects = try Projects()
        defer { projects.remove() }
        let fm = FileManager.default
        let outside = projects.root.appending(path: "outside")
        let precious = outside.appending(path: "precious.txt")
        try projects.write(precious, minutesOld: 6000)
        try projects.age(outside, 6000)
        func link(_ name: String, to target: URL) throws {
            let url = projects.folder.appending(path: name)
            try fm.createSymbolicLink(at: url, withDestinationURL: target)
            var old = [timeval(tv_sec: 1_000_000_000, tv_usec: 0), timeval(tv_sec: 1_000_000_000, tv_usec: 0)]
            #expect(lutimes(url.path, &old) == 0)
        }
        // A transcript that is a link, and a session folder that is one: both sessions stay whole.
        let linked = "\(UUID().uuidString).jsonl"
        try link(linked, to: precious)
        let withLinkedFolder = try projects.session(minutesOld: 6000)
        try link(withLinkedFolder, to: outside)
        #expect(projects.prune() == .init())
        #expect(projects.has(linked) && projects.has("\(withLinkedFolder).jsonl") && projects.has(withLinkedFolder))

        // A link inside an old session's folder goes with it; what it points at stays.
        let inside = try projects.session(minutesOld: 6000, extras: true)
        try link("\(inside)/tool-results/link", to: outside)
        for dir in ["\(inside)/tool-results", inside] { try projects.age(projects.folder.appending(path: dir), 6000) }
        #expect(projects.prune().files == 3)
        #expect(!projects.has("\(inside).jsonl") && !projects.has(inside))
        #expect(fm.fileExists(atPath: precious.path))
    }

    @Test func aLinkedOrMissingProjectFolderIsLeftAlone() throws {
        let projects = try Projects()
        defer { projects.remove() }
        let id = try projects.session(minutesOld: 6000)
        let real = projects.root.appending(path: "real")
        try FileManager.default.moveItem(at: projects.folder, to: real)
        #expect(projects.prune() == .init())
        try FileManager.default.createSymbolicLink(at: projects.folder, withDestinationURL: real)
        #expect(projects.prune() == .init())
        #expect(projects.has("\(id).jsonl"))
    }

    @Test func theSwitchTurnsItOff() {
        #expect(TranscriptPruner.isEnabled(in: [:]))
        #expect(TranscriptPruner.isEnabled(in: ["STARDIVE_KEEP_TRANSCRIPTS": "0"]))
        #expect(!TranscriptPruner.isEnabled(in: ["STARDIVE_KEEP_TRANSCRIPTS": "1"]))
    }

    @Test func theLogLineSaysHowMuchWasReclaimed() {
        #expect(TranscriptPruner.Report().line == nil)
        #expect(TranscriptPruner.Report(files: 3, bytes: 249_500_000).line == "pruned 3 transcript files, 249.5 MB")
        #expect(TranscriptPruner.Report(failures: 1).line == "pruned 0 transcript files, 0.0 MB; couldn't delete 1")
    }
}
