import Foundation
import Testing
@testable import StardiveCore

struct TranscriptArchiverTests {
    static let photo = Data([0xFF, 0xD8, 0xFF, 0xE0] + (0..<3000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
    static func line(_ text: String, image: Data? = nil) -> String {
        let block = image.map { #",{"type":"image","source":{"type":"base64","media_type":"image/jpeg","data":"\#($0.base64EncodedString())"}}"# } ?? ""
        return #"{"type":"user","message":{"content":[{"type":"text","text":"\#(text)"}\#(block)]},"n":1.50}"# + "\n"
    }

    /// A throwaway ~/.claude/projects holding Stardive's folder, and an archive.
    struct Projects {
        let path = TemporaryPath()
        let now = Date()
        var root: URL { path.url }
        var archive: URL { root.appending(path: "archive") }
        var archiver: TranscriptArchiver {
            TranscriptArchiver(projects: root.appending(path: "projects"), workingDirectory: URL(fileURLWithPath: "/Users/g/.local/share/stardive/scratch"), archive: archive)
        }
        var folder: URL { root.appending(path: "projects/-Users-g--local-share-stardive-scratch") }

        init() throws { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }

        func age(_ url: URL, _ hours: Double) throws {
            try FileManager.default.setAttributes([.modificationDate: now - hours * 3600], ofItemAtPath: url.path)
        }

        func write(_ url: URL, _ data: Data = Data("text".utf8), hoursOld: Double) throws {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
            try age(url, hoursOld)
        }

        /// A transcript with an image, and with `extras` its folder holding an image and a text result.
        @discardableResult
        func session(hoursOld: Double, extras: Bool = false) throws -> String {
            let id = UUID().uuidString.lowercased()
            try write(folder.appending(path: "\(id).jsonl"), Data((line("hello", image: photo) + line("bye")).utf8), hoursOld: hoursOld)
            if extras {
                try write(folder.appending(path: "\(id)/tool-results/a.jpg"), photo, hoursOld: hoursOld)
                try write(folder.appending(path: "\(id)/tool-results/b.txt"), Data("a long result".utf8), hoursOld: hoursOld)
                for dir in ["\(id)/tool-results", id] { try age(folder.appending(path: dir), hoursOld) }
            }
            return id
        }

        func has(_ name: String) -> Bool { (try? FileManager.default.attributesOfItem(atPath: folder.appending(path: name).path)) != nil }
        func archived(_ path: String) throws -> String {
            String(decoding: try Gzip.decompress(Data(contentsOf: archive.appending(path: path))), as: UTF8.self)
        }
        var archives: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: archive.path)) ?? []).sorted() }
        func run(protecting id: String? = nil) -> TranscriptArchiver.Report { archiver.run(protecting: id, now: now) }
    }

    @Test func onlyStardivesOwnFolderIsTheTarget() {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let archiver = TranscriptArchiver()
        #expect(archiver.directory.deletingLastPathComponent().path == home.appending(path: ".claude/projects").path)
        #expect(archiver.directory.lastPathComponent.hasSuffix("--local-share-stardive-scratch"))
        #expect(archiver.archive.path == home.appending(path: ".local/share/stardive/transcripts").path)
        #expect(archiver.imageAge == 24 * 3600)
        #expect(archiver.imageAge > TaskLifecycle().replyWindow)
        #expect(TranscriptArchiver.projectName(for: "/Users/g.x_y/é/A1 b") == "-Users-g-x-y---A1-b")
    }

    @Test func afterADayEveryWordIsKeptAndEveryImageIsGone() throws {
        let projects = try Projects()
        let old = try projects.session(hoursOld: 25, extras: true)
        let recent = try projects.session(hoursOld: 23, extras: true)
        let report = projects.run()
        #expect(report.sessions == 1 && report.failures == 0)
        #expect(try projects.archived("\(old)/\(old).jsonl.gz") == Self.line("hello", image: Self.photo)
            .replacingOccurrences(of: Self.photo.base64EncodedString(), with: "[image deleted]") + Self.line("bye"))
        #expect(try projects.archived("\(old)/files/tool-results/b.txt.gz") == "a long result")
        #expect(!FileManager.default.fileExists(atPath: projects.archive.appending(path: "\(old)/files/tool-results/a.jpg.gz").path))
        #expect(!projects.has("\(old).jsonl") && !projects.has(old))
        #expect(projects.has("\(recent).jsonl") && projects.has("\(recent)/tool-results/a.jpg"))
        #expect(projects.archives == [old])
        #expect(projects.run() == .init())
    }

    @Test func anArchiveIsPrivateAndKeepsTheSessionsDate() throws {
        let projects = try Projects()
        let id = try projects.session(hoursOld: 48, extras: true)
        // A folder's own date doesn't count: restoring a backup resets it.
        try projects.age(projects.folder.appending(path: id), 1)
        _ = projects.run()
        let file = try FileManager.default.attributesOfItem(atPath: projects.archive.appending(path: "\(id)/\(id).jsonl.gz").path)
        #expect(file[.posixPermissions] as? Int == 0o600)
        #expect(abs((file[.modificationDate] as! Date).timeIntervalSince(projects.now - 48 * 3600)) < 1)
        #expect(try FileManager.default.attributesOfItem(atPath: projects.archive.appending(path: id).path)[.posixPermissions] as? Int == 0o700)
    }

    /// The archive can't be written, so nothing may be deleted.
    @Test func withoutAnArchiveNothingIsDeleted() throws {
        let projects = try Projects()
        let id = try projects.session(hoursOld: 100, extras: true)
        try projects.write(projects.archive, hoursOld: 0)
        let report = projects.run()
        #expect(report == .init(failures: 1))
        #expect(projects.has("\(id).jsonl") && projects.has("\(id)/tool-results/a.jpg") && projects.has("\(id)/tool-results/b.txt"))
    }

    @Test func aResumedSessionNeverReplacesItsArchive() throws {
        let projects = try Projects()
        let id = try projects.session(hoursOld: 100)
        let transcript = projects.folder.appending(path: "\(id).jsonl")
        let first = try Data(contentsOf: transcript)
        _ = projects.run()
        // Archived, but its deletion failed: the same transcript again needs no second archive.
        try projects.write(transcript, first, hoursOld: 100)
        #expect(projects.run().sessions == 1)
        #expect(projects.archives == [id])
        try projects.write(transcript, Data(Self.line("more").utf8), hoursOld: 50)
        #expect(projects.run().sessions == 1)
        #expect(projects.archives == [id, "\(id)-2"])
        #expect(try projects.archived("\(id)/\(id).jsonl.gz").contains("hello"))
        #expect(try projects.archived("\(id)-2/\(id).jsonl.gz") == Self.line("more"))
    }

    @Test func theResumableSessionStaysHoweverOld() throws {
        let projects = try Projects()
        let current = try projects.session(hoursOld: 100, extras: true)
        let other = try projects.session(hoursOld: 100)
        #expect(projects.run(protecting: current.uppercased()).sessions == 1)
        #expect(projects.has("\(current).jsonl") && projects.has("\(current)/tool-results/a.jpg"))
        #expect(!projects.has("\(other).jsonl"))
    }

    @Test func aSessionWhoseFolderJustChangedStays() throws {
        let projects = try Projects()
        let id = try projects.session(hoursOld: 100, extras: true)
        try projects.age(projects.folder.appending(path: "\(id)/tool-results/a.jpg"), 1)
        #expect(projects.run() == .init())
        #expect(projects.has("\(id).jsonl") && projects.has("\(id)/tool-results/a.jpg"))
    }

    @Test func anythingUnrecognisedAndEveryOtherProjectStays() throws {
        let projects = try Projects()
        let orphan = UUID().uuidString.lowercased()
        let kept = ["notes.txt", "notes.jsonl", "agent-abc.jsonl", "memory/MEMORY.md", "\(UUID().uuidString).json", "\(orphan)/tool-results/a.jpg"]
        for name in kept { try projects.write(projects.folder.appending(path: name), hoursOld: 100) }
        let other = projects.root.appending(path: "projects/-Users-g-stardive/\(UUID().uuidString).jsonl")
        try projects.write(other, hoursOld: 100)
        let folderNamedLikeATranscript = "\(UUID().uuidString).jsonl"
        try projects.write(projects.folder.appending(path: "\(folderNamedLikeATranscript)/x"), hoursOld: 100)
        try projects.age(projects.folder.appending(path: folderNamedLikeATranscript), 100)
        #expect(projects.run() == .init())
        for name in kept + [folderNamedLikeATranscript] { #expect(projects.has(name), "\(name)") }
        #expect(FileManager.default.fileExists(atPath: other.path))
    }

    /// A link anywhere in a session leaves the whole session alone.
    @Test func symlinksAreNeverFollowed() throws {
        let projects = try Projects()
        let outside = projects.root.appending(path: "outside")
        let precious = outside.appending(path: "precious.txt")
        try projects.write(precious, hoursOld: 100)
        try projects.age(outside, 100)
        func link(_ name: String, to target: URL) throws {
            let url = projects.folder.appending(path: name)
            try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
            var old = [timeval(tv_sec: 1_000_000_000, tv_usec: 0), timeval(tv_sec: 1_000_000_000, tv_usec: 0)]
            #expect(lutimes(url.path, &old) == 0)
        }
        let linked = "\(UUID().uuidString).jsonl"
        try link(linked, to: precious)
        let withLinkedFolder = try projects.session(hoursOld: 100)
        try link(withLinkedFolder, to: outside)
        let inside = try projects.session(hoursOld: 100, extras: true)
        try link("\(inside)/tool-results/link", to: outside)
        for dir in ["\(inside)/tool-results", inside] { try projects.age(projects.folder.appending(path: dir), 100) }
        #expect(projects.run() == .init())
        #expect(projects.has(linked) && projects.has("\(withLinkedFolder).jsonl") && projects.has("\(inside)/tool-results/link"))
        #expect(FileManager.default.fileExists(atPath: precious.path))
    }

    @Test func aLinkedOrMissingProjectFolderIsLeftAlone() throws {
        let projects = try Projects()
        let id = try projects.session(hoursOld: 100)
        let real = projects.root.appending(path: "real")
        try FileManager.default.moveItem(at: projects.folder, to: real)
        #expect(projects.run() == .init())
        try FileManager.default.createSymbolicLink(at: projects.folder, withDestinationURL: real)
        #expect(projects.run() == .init())
        #expect(projects.has("\(id).jsonl"))
    }

    @Test(arguments: ["/9j/", "iVBORw0KGgo", "R0lGOD", "UklGR"]) func everyImageKindIsFound(_ head: String) {
        let image = head + String(repeating: "Ab+/", count: 400) + "=="
        let text = #"{"a":"\#(image)","b":"data:image/png;base64,\#(image)","signature":"\#(String(repeating: "Zz9/", count: 900))","id":"\#(head)short"}"#
        let kept = String(decoding: TranscriptArchiver.withoutImages(Data(text.utf8)), as: UTF8.self)
        #expect(kept == text.replacingOccurrences(of: image, with: "[image deleted]"))
    }

    @Test func gzipReturnsWhatItWasGivenAndRefusesADamagedFile() throws {
        for data in [Data(), Data("a".utf8), Data((0..<900_000).map { UInt8(truncatingIfNeeded: $0 &* $0 >> 7) })] {
            #expect(try Gzip.decompress(Gzip.compress(data)) == data)
        }
        let packed = try Gzip.compress(Data(repeating: 7, count: 5000))
        #expect(throws: DesktopError.self) { try Gzip.decompress(packed.dropLast(9)) }
    }

    @Test func theSwitchTurnsItOff() {
        #expect(TranscriptArchiver.isEnabled(in: [:]))
        #expect(TranscriptArchiver.isEnabled(in: ["STARDIVE_KEEP_TRANSCRIPTS": "0"]))
        #expect(!TranscriptArchiver.isEnabled(in: ["STARDIVE_KEEP_TRANSCRIPTS": "1"]))
    }

    @Test func theLogLineSaysHowMuchWasReclaimed() {
        #expect(TranscriptArchiver.Report().line == nil)
        #expect(TranscriptArchiver.Report(sessions: 3, bytesBefore: 249_500_000, bytesAfter: 1_250_000).line == "archived 3 transcripts without images, 249.5 MB to 1.2 MB")
        #expect(TranscriptArchiver.Report(failures: 1).line == "archived 0 transcripts without images, 0.0 MB to 0.0 MB; left 1 as they were")
    }
}
