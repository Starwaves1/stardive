import Darwin
import Foundation

/// Tokens one result used, by kind.
public struct Tokens: Codable, Sendable, Equatable {
    public var input = 0
    public var output = 0
    public var cacheRead = 0
    public var cacheWrite5m = 0
    public var cacheWrite1h = 0

    public init(input: Int = 0, output: Int = 0, cacheRead: Int = 0, cacheWrite5m: Int = 0, cacheWrite1h: Int = 0) {
        (self.input, self.output, self.cacheRead, self.cacheWrite5m, self.cacheWrite1h) = (input, output, cacheRead, cacheWrite5m, cacheWrite1h)
    }

    /// Everything the model read: fresh input plus cache reads and writes.
    public var read: Int { input + cacheRead + cacheWrite5m + cacheWrite1h }

    static func + (a: Tokens, b: Tokens) -> Tokens {
        Tokens(input: a.input + b.input, output: a.output + b.output, cacheRead: a.cacheRead + b.cacheRead,
               cacheWrite5m: a.cacheWrite5m + b.cacheWrite5m, cacheWrite1h: a.cacheWrite1h + b.cacheWrite1h)
    }

    enum CodingKeys: String, CodingKey {
        case input, output, cacheRead = "cache_read", cacheWrite5m = "cache_write_5m", cacheWrite1h = "cache_write_1h"
    }
}

/// API list prices per million tokens; cache writes cost 1.25× input (5 min) or 2× (1 h).
public enum Pricing {
    public struct Rate: Sendable, Equatable {
        public let input, output, cacheRead: Double
    }

    public static let rates: [String: Rate] = [
        "opus": Rate(input: 4, output: 20, cacheRead: 0.20),
        "sonnet": Rate(input: 2, output: 10, cacheRead: 0.10),
        "haiku": Rate(input: 0.10, output: 0.50, cacheRead: 0.01),
    ]

    public static func rate(for model: String) -> Rate? {
        rates.first { model.lowercased().contains($0.key) }?.value
    }

    public static func usd(_ model: String, _ t: Tokens) -> Double? {
        guard let r = rate(for: model) else { return nil }
        let perToken = 1e-6
        return (Double(t.input) * r.input + Double(t.output) * r.output + Double(t.cacheRead) * r.cacheRead
            + Double(t.cacheWrite5m) * r.input * 1.25 + Double(t.cacheWrite1h) * r.input * 2) * perToken
    }
}

/// One finished result: what it used and what it would cost at API prices. Never any content.
public struct UsageRecord: Codable, Sendable, Equatable {
    public var at: Date
    public var model: String
    public var tokens: Tokens
    public var models: [String: Tokens]
    /// Our figure from `Pricing`; nil when a model isn't priced.
    public var usd: Double?
    /// claude's own `costUSD` for the same result.
    public var claudeUSD: Double?
    public var steps: Int
    public var durationMs: Int
    /// "claude-code" for a Claude Code subtask; nil for Stardive's own sessions.
    public var source: String?

    enum CodingKeys: String, CodingKey {
        case at, model, tokens, models, usd, claudeUSD = "claude_usd", steps, durationMs = "duration_ms", source
    }

    /// "≈ $0.04 · 12.3k in / 820 out", with claude's figure added when it differs by more than 10%.
    public var line: String {
        var cost = usd.map { "≈ \(Self.dollars($0))" } ?? "≈ ?"
        if let claudeUSD, abs(claudeUSD - (usd ?? 0)) > max(0.005, 0.1 * claudeUSD) { cost += " (claude: \(Self.dollars(claudeUSD)))" }
        return "\(cost) · \(Self.count(tokens.read)) in / \(Self.count(tokens.output)) out"
    }

    public static func dollars(_ usd: Double) -> String {
        usd > 0 && usd < 0.01 ? "<$0.01" : String(format: "$%.2f", usd)
    }

    public static func count(_ n: Int) -> String {
        switch n {
        case 1_000_000...: String(format: "%.1fM", Double(n) / 1_000_000)
        case 1000...: String(format: "%.1fk", Double(n) / 1000)
        default: "\(n)"
        }
    }
}

/// Turns one session's `result` events into records, each counted once: claude reports usage since the last result,
/// and a result index seen before is skipped.
public struct UsageMeter: Sendable {
    private var seen = Set<Int>()
    /// Results recorded in this session; 1 means the record just made was the session's first.
    public private(set) var recorded = 0
    private var lastCumulative: [String: Tokens] = [:]

    public init() {}

    public mutating func record(_ result: JSONValue, steps: Int, at now: Date) -> UsageRecord? {
        if let index = result["result_index"]?.int {
            guard seen.insert(index).inserted else { return nil }
        }
        let cumulative = Self.models(result["modelUsage"])
        var models = Self.models(result["model_usage_since_last_result"])
        if models.isEmpty, !cumulative.isEmpty {
            for (name, total) in cumulative {
                let before = lastCumulative[name] ?? Tokens()
                models[name] = Tokens(input: total.input - before.input, output: total.output - before.output,
                                      cacheRead: total.cacheRead - before.cacheRead, cacheWrite5m: total.cacheWrite5m - before.cacheWrite5m,
                                      cacheWrite1h: total.cacheWrite1h - before.cacheWrite1h)
            }
        }
        if !cumulative.isEmpty { lastCumulative = cumulative }
        guard !models.isEmpty else { return nil }
        recorded += 1
        let costs = result["model_usage_since_last_result"]?.object?.values.compactMap { $0["costUSD"]?.double } ?? []
        let priced = models.map { Pricing.usd($0.key, $0.value) }
        let tokens = models.values.reduce(Tokens(), +)
        return UsageRecord(at: now, model: models.max { $0.value.read < $1.value.read }?.key ?? "",
                           tokens: tokens, models: models,
                           usd: priced.contains(nil) ? nil : priced.compactMap { $0 }.reduce(0, +),
                           claudeUSD: costs.isEmpty ? nil : costs.reduce(0, +),
                           steps: steps, durationMs: result["duration_ms"]?.int ?? 0)
    }

    static func models(_ value: JSONValue?) -> [String: Tokens] {
        guard let object = value?.object else { return [:] }
        return object.mapValues { m in
            let written = m["cacheCreationInputTokens"]?.int ?? 0
            let oneHour = m["cacheCreationEphemeral1hInputTokens"]?.int ?? 0
            return Tokens(input: m["inputTokens"]?.int ?? 0, output: m["outputTokens"]?.int ?? 0,
                          cacheRead: m["cacheReadInputTokens"]?.int ?? 0,
                          cacheWrite5m: m["cacheCreationEphemeral5mInputTokens"]?.int ?? max(written - oneHour, 0),
                          cacheWrite1h: oneHour)
        }
    }
}

/// A session's first result writing far more to the cache than Stardive's own setup does (~13k tokens with Stardive's argv)
/// means something extra loaded, such as connectors or a full toolset by mistake. That result covers the whole first turn,
/// so each step's screenshot and answer (up to 3.7k tokens a step in 57 sessions) is allowed for.
public enum UsageGuard {
    public static let heavyStart = 30_000
    static let perStep = 4_000

    public static func heavyStart(_ record: UsageRecord) -> String? {
        let written = record.tokens.cacheWrite5m + record.tokens.cacheWrite1h
        return written > heavyStart + record.steps * perStep ? "heavy session start: \(UsageRecord.count(written)) tokens cached" : nil
    }
}

/// ~/.local/share/stardive/usage.jsonl (0600): one line per finished result. The file only grows, so its summary is kept
/// and each appended record added to it; the file is read again when something else changed it or a new day began.
public final class UsageLog: @unchecked Sendable {
    public let url: URL
    private let lock = NSLock()
    private var cache: Cache?

    private struct Cache {
        var file: FileVersion
        let starts: UsageSummary.Starts
        var summary: UsageSummary
    }

    /// Differs whenever the file was written to or replaced.
    private struct FileVersion: Equatable {
        let inode: UInt64
        let size: Int64
        let seconds, nanoseconds: Int

        init?(_ url: URL) {
            var info = stat()
            guard stat(url.path, &info) == 0 else { return nil }
            (inode, size) = (info.st_ino, info.st_size)
            (seconds, nanoseconds) = (info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec)
        }
    }

    public static var defaultURL: URL { StardiveLog.directory.appending(path: "usage.jsonl") }

    public init(url: URL = UsageLog.defaultURL) {
        self.url = url
    }

    public func append(_ record: UsageRecord) throws {
        try lock.withLock {
            let current = cache.flatMap { $0.file == FileVersion(url) ? $0 : nil }
            cache = nil
            let line = try write(record)
            guard var next = current, let file = FileVersion(url),
                  file.inode == next.file.inode, file.size == next.file.size + Int64(line.count),
                  // As the file holds it: dates there are whole seconds.
                  let stored = try? Self.decoder().decode(UsageRecord.self, from: line) else { return }
            next.summary.add(stored, starts: next.starts)
            next.file = file
            cache = next
        }
    }

    /// Returns the line written.
    private func write(_ record: UsageRecord) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = .sortedKeys
        let line = try encoder.encode(record) + [0x0A]
        if !FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: line)
        return line
    }

    public func records() -> [UsageRecord] { Self.records(in: text()) }

    private func text() -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }

    private static func records(in text: String) -> [UsageRecord] {
        let decoder = decoder()
        return text.split(separator: "\n").compactMap { try? decoder.decode(UsageRecord.self, from: Data($0.utf8)) }
    }

    private static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    public func reset() throws {
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }

    public func summary(now: Date = Date(), calendar: Calendar = .current) -> UsageSummary {
        let starts = UsageSummary.Starts(now: now, calendar: calendar)
        return lock.withLock {
            // Taken before reading, so a write during the read shows as a change next time.
            let file = FileVersion(url)
            if let cache, cache.file == file, cache.starts == starts { return cache.summary }
            let text = text()
            let summary = UsageSummary(Self.records(in: text), starts: starts)
            // After half a line, or in a file that can't be read, an appended record isn't readable either: don't count on it.
            cache = text.hasSuffix("\n") ? file.map { Cache(file: $0, starts: starts, summary: summary) } : nil
            return summary
        }
    }
}

public struct UsageSummary: Sendable, Equatable {
    public struct Totals: Sendable, Equatable {
        public var usd = 0.0
        public var claudeUSD = 0.0
        public var results = 0
        public var tokens = Tokens()

        public init() {}

        mutating func add(_ r: UsageRecord) {
            usd += r.usd ?? 0
            claudeUSD += r.claudeUSD ?? 0
            results += 1
            tokens = tokens + r.tokens
        }
    }

    public var today = Totals()
    public var week = Totals()
    public var month = Totals()
    public var all = Totals()
    public var byModel: [String: Totals] = [:]

    /// When the current day, week and month began, in `calendar`'s time zone (the user's local one in the app).
    struct Starts: Equatable {
        let day, week, month: Date

        init(now: Date, calendar: Calendar) {
            day = calendar.startOfDay(for: now)
            week = calendar.dateInterval(of: .weekOfYear, for: now)?.start ?? day
            month = calendar.dateInterval(of: .month, for: now)?.start ?? day
        }
    }

    public init() {}

    public init(_ records: [UsageRecord], now: Date, calendar: Calendar) {
        self.init(records, starts: Starts(now: now, calendar: calendar))
    }

    init(_ records: [UsageRecord], starts: Starts) {
        for r in records { add(r, starts: starts) }
    }

    mutating func add(_ r: UsageRecord, starts: Starts) {
        all.add(r)
        if r.at >= starts.day { today.add(r) }
        if r.at >= starts.week { week.add(r) }
        if r.at >= starts.month { month.add(r) }
        for (model, tokens) in r.models {
            var one = r
            one.tokens = tokens
            one.usd = Pricing.usd(model, tokens)
            one.claudeUSD = nil
            byModel[model, default: Totals()].add(one)
        }
    }

    public var menuLine: String {
        "Today ≈ \(UsageRecord.dollars(today.usd)) · This week ≈ \(UsageRecord.dollars(week.usd))"
    }
}
