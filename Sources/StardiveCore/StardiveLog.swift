import Foundation

/// Append-only debug log of actions, one line each. Callers never pass typed text, speech or window titles.
public final class StardiveLog: @unchecked Sendable {
    public static let shared = StardiveLog(url: StardiveLog.directory.appending(path: "stardive.log"))

    public static var directory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: ".local/share/stardive")
    }

    private let url: URL
    private let lock = NSLock()
    private let formatter = ISO8601DateFormatter()

    public init(url: URL) {
        self.url = url
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    }

    public func write(_ source: String, _ message: String) {
        let line = Data("\(formatter.string(from: Date())) [\(source) \(getpid())] \(message.replacing("\n", with: " | "))\n".utf8)
        lock.withLock {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(line)
                try? handle.close()
            } else {
                try? line.write(to: url)
            }
        }
    }
}
