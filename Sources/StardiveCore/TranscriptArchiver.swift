import Foundation
import zlib

/// Moves the transcripts of Stardive's ended claude sessions into an archive kept for good: every word, compressed, without
/// the images. A session's files are deleted only once its archive has been read back and matches. It looks in one folder
/// only, the one claude keeps for Stardive's scratch folder, and leaves anything it doesn't recognise.
public struct TranscriptArchiver: Sendable {
    /// How long images are kept.
    public static let defaultImageAge: TimeInterval = 86_400

    public let directory: URL
    /// Outside ~/.claude/projects, where claude deletes what is older than its `cleanupPeriodDays`.
    public let archive: URL
    public let imageAge: TimeInterval

    public init(projects: URL = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".claude/projects"),
                workingDirectory: URL = SessionFactory.workingDirectory,
                archive: URL = StardiveLog.directory.appending(path: "transcripts"), imageAge: TimeInterval = defaultImageAge) {
        directory = projects.appending(path: Self.projectName(for: workingDirectory.path))
        self.archive = archive
        self.imageAge = imageAge
    }

    /// claude's folder name for sessions run in `path`: every UTF-16 unit but ASCII letters and digits becomes a dash.
    /// claude resolves symlinks and shortens very long names first; such a path names no folder here, so nothing is touched.
    static func projectName(for path: String) -> String {
        String(decoding: path.utf16.map { unit in
            switch unit {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A: unit
            default: 0x2D
            }
        }, as: UTF16.self)
    }

    /// `STARDIVE_KEEP_TRANSCRIPTS=1` (anything but empty or 0) leaves every transcript where claude put it, images and all.
    public static func isEnabled(in environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        ["", "0"].contains(environment["STARDIVE_KEEP_TRANSCRIPTS"] ?? "")
    }

    public struct Report: Sendable, Equatable {
        public var sessions = 0
        public var bytesBefore = 0
        public var bytesAfter = 0
        public var failures = 0

        /// The log line, or nil when there was nothing to do.
        public var line: String? {
            guard sessions > 0 || failures > 0 else { return nil }
            func megabytes(_ bytes: Int) -> String { String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), Double(bytes) / 1_000_000) }
            return "archived \(sessions) transcripts without images, \(megabytes(bytesBefore)) MB to \(megabytes(bytesAfter)) MB"
                + (failures > 0 ? "; left \(failures) as they were" : "")
        }
    }

    /// Archives each session untouched for `imageAge` before `now`, except `sessionID`, the one Stardive may still resume.
    public func run(protecting sessionID: String?, now: Date = Date()) -> Report {
        let fm = FileManager.default
        var report = Report()
        guard type(of: directory) == .typeDirectory,
              let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return report }
        let protected = sessionID.flatMap(UUID.init(uuidString:))
        for name in names where name.hasSuffix(".jsonl") {
            let id = String(name.dropLast(".jsonl".count))
            guard let uuid = UUID(uuidString: id), uuid != protected else { continue }
            guard let session = session(id), now.timeIntervalSince(session.modified) > imageAge else { continue }
            do {
                report.bytesAfter += try autoreleasepool { try store(session) }
                // The transcript goes last: if this is cut short, the next run still finds the session.
                if session.hasFolder { try fm.removeItem(at: directory.appending(path: id)) }
                try fm.removeItem(at: directory.appending(path: name))
                report.sessions += 1
                report.bytesBefore += session.bytes
            } catch {
                report.failures += 1
            }
        }
        return report
    }

    private struct Session {
        let id: String
        var modified: Date
        var bytes: Int
        var hasFolder = false
        /// Paths of the files in its folder, within that folder.
        var files: [String] = []
    }

    /// A session's files and its newest file's date, or nil (so it's left alone) unless it is a plain transcript with, at most, a
    /// real folder beside it that holds only plain files and folders.
    private func session(_ id: String) -> Session? {
        let fm = FileManager.default
        let transcript = directory.appending(path: "\(id).jsonl"), folder = directory.appending(path: id)
        guard let attributes = try? fm.attributesOfItem(atPath: transcript.path), attributes[.type] as? FileAttributeType == .typeRegular,
              let modified = attributes[.modificationDate] as? Date else { return nil }
        var found = Session(id: id, modified: modified, bytes: attributes[.size] as? Int ?? 0)
        guard let kind = type(of: folder) else { return found }
        guard kind == .typeDirectory, let inside = try? fm.subpathsOfDirectory(atPath: folder.path) else { return nil }
        found.hasFolder = true
        for path in [""] + inside {
            guard let attributes = try? fm.attributesOfItem(atPath: folder.appending(path: path).path),
                  let modified = attributes[.modificationDate] as? Date else { return nil }
            switch attributes[.type] as? FileAttributeType {
            // A folder's date says when a file came or went, and copying a backup back resets it.
            case .typeDirectory?: continue
            case .typeRegular?: found.files.append(path)
            default: return nil
            }
            found.modified = max(found.modified, modified)
            found.bytes += attributes[.size] as? Int ?? 0
        }
        return found
    }

    /// Writes the session's archive, checks it and returns its size. It is built under another name, so a folder named
    /// after a session is always whole.
    private func store(_ session: Session) throws -> Int {
        let fm = FileManager.default
        let folder = directory.appending(path: session.id)
        let transcript = Self.withoutImages(try Data(contentsOf: directory.appending(path: "\(session.id).jsonl"), options: .alwaysMapped))
        let partial = archive.appending(path: ".partial-\(session.id)")
        try? fm.removeItem(at: partial)
        try fm.createDirectory(at: partial, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: partial) }
        var size = try write(transcript, to: partial.appending(path: "\(session.id).jsonl.gz"), modified: session.modified)
        for path in session.files {
            let data = try Data(contentsOf: folder.appending(path: path), options: .alwaysMapped)
            if Self.isImage(data) { continue }
            let target = partial.appending(path: "files/\(path).gz")
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            size += try write(Self.withoutImages(data), to: target, modified: session.modified)
        }
        // An archive is never replaced: a session resumed after it was archived gets a second folder. One archived before,
        // whose files then couldn't be deleted, needs none.
        var destination = archive.appending(path: session.id), copy = 2
        while type(of: destination) != nil {
            if Self.holds(destination, everythingIn: partial) { return size }
            destination = archive.appending(path: "\(session.id)-\(copy)")
            copy += 1
        }
        try fm.moveItem(at: partial, to: destination)
        return size
    }

    private func write(_ data: Data, to url: URL, modified: Date) throws -> Int {
        let packed = try Gzip.compress(data)
        try packed.write(to: url)
        guard try Gzip.decompress(Data(contentsOf: url)) == data else { throw DesktopError("the archive didn't match") }
        try FileManager.default.setAttributes([.posixPermissions: 0o600, .modificationDate: modified], ofItemAtPath: url.path)
        return packed.count
    }

    private static func holds(_ archived: URL, everythingIn folder: URL) -> Bool {
        let fm = FileManager.default
        guard let paths = try? fm.subpathsOfDirectory(atPath: folder.path) else { return false }
        return paths.allSatisfy { path in
            let file = folder.appending(path: path)
            return !path.hasSuffix(".gz") || fm.contentsEqual(atPath: file.path, andPath: archived.appending(path: path).path)
        }
    }

    /// What is at `url` itself, without following a symlink; nil when nothing is.
    private func type(of url: URL) -> FileAttributeType? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType
    }

    // MARK: Images

    static let imageNote = "[image deleted]"
    /// How JPEG, PNG, GIF and WebP files begin, and how that looks in base64.
    private static let heads: [[UInt8]] = [[0xFF, 0xD8, 0xFF], [0x89, 0x50, 0x4E, 0x47], Array("GIF8".utf8), Array("RIFF".utf8)]
    private static let base64Heads = ["/9j/", "iVBORw0KGgo", "R0lGOD", "UklGR"].map { Array($0.utf8) }
    /// Shorter runs are words or ids that happen to start like an image.
    private static let shortestImage = 1000
    private static let isBase64: [Bool] = (0...255).map { byte in
        switch UInt8(byte) {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2B, 0x2F, 0x3D: true
        default: false
        }
    }

    static func isImage(_ data: Data) -> Bool { heads.contains { data.starts(with: $0) } }

    /// `data` with each base64 image replaced by `imageNote`, and every other byte as it was.
    static func withoutImages(_ data: Data) -> Data {
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var kept = Data()
            var copied = 0, i = 0
            isBase64.withUnsafeBufferPointer { isBase64 in
                while i < bytes.count {
                    guard isBase64[Int(bytes[i])] else { i += 1; continue }
                    let start = i
                    while i < bytes.count, isBase64[Int(bytes[i])] { i += 1 }
                    guard i - start >= shortestImage, base64Heads.contains(where: { bytes[start...].starts(with: $0) }) else { continue }
                    kept.append(contentsOf: bytes[copied..<start])
                    kept.append(contentsOf: imageNote.utf8)
                    copied = i
                }
            }
            kept.append(contentsOf: bytes[copied...])
            return kept
        }
    }
}

/// gzip files, which `gunzip` and every other tool can read.
enum Gzip {
    /// zlib's window size for a gzip header and checksum in place of its own.
    private static let window = MAX_WBITS + 16
    private static let chunk = 1 << 18

    static func compress(_ data: Data) throws -> Data {
        var stream = z_stream()
        guard deflateInit2_(&stream, Z_BEST_COMPRESSION, Z_DEFLATED, window, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK
        else { throw DesktopError("couldn't start compressing") }
        defer { deflateEnd(&stream) }
        return try pump(&stream, data) { deflate(&$0, Z_FINISH) }
    }

    static func decompress(_ data: Data) throws -> Data {
        var stream = z_stream()
        guard inflateInit2_(&stream, window, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK
        else { throw DesktopError("couldn't start decompressing") }
        defer { inflateEnd(&stream) }
        return try pump(&stream, data) { inflate(&$0, Z_NO_FLUSH) }
    }

    /// Runs `step` over all of `data` until zlib says the stream is whole.
    private static func pump(_ stream: inout z_stream, _ data: Data, _ step: (inout z_stream) -> Int32) throws -> Data {
        guard data.count <= Int(UInt32.max) else { throw DesktopError("too big to compress") }
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: chunk)
        try data.withUnsafeBytes { (input: UnsafeRawBufferPointer) in
            stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: UInt8.self).baseAddress)
            stream.avail_in = UInt32(input.count)
            var status = Z_OK
            while status != Z_STREAM_END {
                try buffer.withUnsafeMutableBufferPointer { out in
                    stream.next_out = out.baseAddress
                    stream.avail_out = UInt32(out.count)
                    status = step(&stream)
                    let written = out.count - Int(stream.avail_out)
                    guard status == Z_STREAM_END || (status == Z_OK && written > 0) else { throw DesktopError("zlib error \(status)") }
                    output.append(contentsOf: out.prefix(written))
                }
            }
        }
        return output
    }
}
