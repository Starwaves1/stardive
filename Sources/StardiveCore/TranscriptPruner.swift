import Foundation

/// Deletes the transcripts of Stardive's ended claude sessions, which hold every screenshot sent to Claude. It looks in
/// one folder only, the one claude keeps for Stardive's scratch folder, and leaves anything it doesn't recognise.
public struct TranscriptPruner: Sendable {
    /// Well past the 3-minute reply window, the only time an ended turn can still be continued.
    public static let defaultRetention: TimeInterval = 3600

    public let directory: URL
    public let retention: TimeInterval

    public init(projects: URL = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".claude/projects"),
                workingDirectory: URL = SessionFactory.workingDirectory, retention: TimeInterval = defaultRetention) {
        directory = projects.appending(path: Self.projectName(for: workingDirectory.path))
        self.retention = retention
    }

    /// claude's folder name for sessions run in `path`: every UTF-16 unit but ASCII letters and digits becomes a dash.
    /// claude resolves symlinks and shortens very long names first; such a path names no folder here, so nothing is deleted.
    static func projectName(for path: String) -> String {
        String(decoding: path.utf16.map { unit in
            switch unit {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A: unit
            default: 0x2D
            }
        }, as: UTF16.self)
    }

    /// `STARDIVE_KEEP_TRANSCRIPTS=1` (anything but empty or 0) turns pruning off.
    public static func isEnabled(in environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        ["", "0"].contains(environment["STARDIVE_KEEP_TRANSCRIPTS"] ?? "")
    }

    public struct Report: Sendable, Equatable {
        public var files = 0
        public var bytes = 0
        public var failures = 0

        /// The log line, or nil when there was nothing to do.
        public var line: String? {
            guard files > 0 || failures > 0 else { return nil }
            let megabytes = String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), Double(bytes) / 1_000_000)
            return "pruned \(files) transcript files, \(megabytes) MB" + (failures > 0 ? "; couldn't delete \(failures)" : "")
        }
    }

    /// Deletes each session untouched since `retention` before `now`, except `sessionID`, the one Stardive may still resume.
    public func prune(protecting sessionID: String?, now: Date = Date()) -> Report {
        let fm = FileManager.default
        var report = Report()
        guard type(of: directory) == .typeDirectory,
              let names = try? fm.contentsOfDirectory(atPath: directory.path) else { return report }
        let protected = sessionID.flatMap(UUID.init(uuidString:))
        for name in names where name.hasSuffix(".jsonl") {
            let stem = String(name.dropLast(".jsonl".count))
            guard let id = UUID(uuidString: stem), id != protected else { continue }
            let transcript = directory.appending(path: name), extras = directory.appending(path: stem)
            guard let session = contents(transcript: transcript, extras: extras),
                  now.timeIntervalSince(session.modified) > retention else { continue }
            do {
                // The transcript goes last: if this is cut short, the next run still finds the session.
                if session.hasExtras { try fm.removeItem(at: extras) }
                try fm.removeItem(at: transcript)
                report.files += session.files
                report.bytes += session.bytes
            } catch {
                report.failures += 1
            }
        }
        return report
    }

    private struct Contents {
        var modified: Date
        var files: Int
        var bytes: Int
        var hasExtras: Bool
    }

    /// A session's size and its newest change anywhere, or nil (so it's kept) unless it's a plain transcript with, at
    /// most, a real folder beside it, all of it readable.
    private func contents(transcript: URL, extras: URL) -> Contents? {
        let fm = FileManager.default
        guard let attributes = try? fm.attributesOfItem(atPath: transcript.path), attributes[.type] as? FileAttributeType == .typeRegular,
              let modified = attributes[.modificationDate] as? Date else { return nil }
        var found = Contents(modified: modified, files: 1, bytes: attributes[.size] as? Int ?? 0, hasExtras: false)
        guard let kind = type(of: extras) else { return found }
        guard kind == .typeDirectory, let inside = try? fm.subpathsOfDirectory(atPath: extras.path) else { return nil }
        found.hasExtras = true
        for path in [extras.path] + inside.map({ extras.appending(path: $0).path }) {
            guard let attributes = try? fm.attributesOfItem(atPath: path), let modified = attributes[.modificationDate] as? Date else { return nil }
            found.modified = max(found.modified, modified)
            guard attributes[.type] as? FileAttributeType != .typeDirectory else { continue }
            found.files += 1
            found.bytes += attributes[.size] as? Int ?? 0
        }
        return found
    }

    /// What is at `url` itself, without following a symlink; nil when nothing is.
    private func type(of url: URL) -> FileAttributeType? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType
    }
}
