import Foundation
import Testing
@testable import StardiveCore

struct UsageTests {
    static let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(path: "Fixtures/haiku-two-results.jsonl")

    func results() throws -> [JSONValue] {
        try String(contentsOf: Self.fixture, encoding: .utf8).split(separator: "\n").flatMap { line in
            StreamJSON.events(fromLine: line).compactMap { if case .usage(let r) = $0 { r } else { nil } }
        }
    }

    @Test func realResultLinesBecomeOneRecordEach() throws {
        let lines = try results()
        #expect(lines.count == 2)
        var meter = UsageMeter()
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        let firstMaybe = meter.record(lines[0], steps: 0, at: t0)
        let first = try #require(firstMaybe)
        #expect(first.model == "claude-haiku-5-5")
        #expect(first.tokens == Tokens(input: 1232, output: 21, cacheRead: 0, cacheWrite5m: 0, cacheWrite1h: 13313))
        #expect(abs(first.usd! - 0.0027963) < 1e-9)
        #expect(abs(first.claudeUSD! - 0.0027963) < 1e-9)
        let secondMaybe = meter.record(lines[1], steps: 3, at: t0 + 2)
        let second = try #require(secondMaybe)
        #expect(second.tokens == Tokens(input: 2, output: 3, cacheRead: 9758, cacheWrite5m: 0, cacheWrite1h: 3612))
        #expect(abs(second.usd! - 0.00082168) < 1e-9)
        #expect(abs(second.claudeUSD! - 0.00082168) < 1e-9)
        #expect(second.steps == 3)
        #expect(first.line == "≈ <$0.01 · 14.5k in / 21 out")
        var differing = first
        differing.claudeUSD = 0.19
        differing.usd = 0.04
        #expect(differing.line == "≈ $0.04 (claude: $0.19) · 14.5k in / 21 out")
    }

    @Test func aResultIsNeverCountedTwice() throws {
        let lines = try results()
        var meter = UsageMeter()
        let counted = [lines[0], lines[0], lines[1], lines[1]].map { meter.record($0, steps: 0, at: Date()) != nil }
        #expect(counted == [true, false, true, false])
    }

    @Test func withoutClaudesDeltaTheCumulativeTotalsAreDiffed() throws {
        let lines = try results().map { line -> JSONValue in
            guard case .object(var o) = line else { return line }
            o["model_usage_since_last_result"] = nil
            o["result_index"] = nil
            return .object(o)
        }
        var meter = UsageMeter()
        _ = meter.record(lines[0], steps: 0, at: Date())
        let secondMaybe = meter.record(lines[1], steps: 0, at: Date())
        let second = try #require(secondMaybe)
        #expect(second.tokens == Tokens(input: 2, output: 3, cacheRead: 9758, cacheWrite5m: 0, cacheWrite1h: 3612))
        #expect(second.claudeUSD == nil)
    }

    @Test func dollarMathFollowsThePriceTable() {
        let t = Tokens(input: 1_000_000, output: 1_000_000, cacheRead: 1_000_000, cacheWrite5m: 1_000_000, cacheWrite1h: 1_000_000)
        #expect(abs(Pricing.usd("claude-sonnet-5-5", t)! - (2 + 10 + 0.10 + 2.5 + 4)) < 1e-9)
        #expect(abs(Pricing.usd("claude-opus-5-5", t)! - (4 + 20 + 0.20 + 5 + 8)) < 1e-9)
        #expect(abs(Pricing.usd("claude-haiku-5-5", t)! - (0.10 + 0.50 + 0.01 + 0.125 + 0.2)) < 1e-12)
        #expect(Pricing.usd("gpt-9", t) == nil)
        #expect(UsageRecord.dollars(0.004) == "<$0.01")
        #expect(UsageRecord.count(820) == "820")
        #expect(UsageRecord.count(12_340) == "12.3k")
    }

    @Test func rollupsSplitAtLocalMidnightWeekAndMonth() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        calendar.firstWeekday = 1
        func at(_ day: Int, _ hour: Int, _ minute: Int = 0, month: Int = 12) -> Date {
            calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: hour, minute: minute))!
        }
        func record(_ date: Date, _ usd: Double) -> UsageRecord {
            UsageRecord(at: date, model: "claude-sonnet-5-5", tokens: Tokens(input: 10), models: ["claude-sonnet-5-5": Tokens(input: 10)],
                        usd: usd, claudeUSD: usd * 2, steps: 1, durationMs: 1)
        }
        let now = at(17, 9)
        let s = UsageSummary([record(at(16, 23, 30), 1), record(at(17, 0, 30), 2), record(at(13, 12), 4), record(at(12, 23, 59), 8),
                              record(at(30, 12, month: 11), 16)], now: now, calendar: calendar)
        #expect(s.today.usd == 2)
        #expect(s.week.usd == 7)
        #expect(s.month.usd == 15)
        #expect(s.all.usd == 31)
        #expect(s.all.results == 5)
        #expect(s.all.claudeUSD == 62)
        #expect(s.byModel["claude-sonnet-5-5"]?.results == 5)
        #expect(s.menuLine == "Today ≈ $2.00 · This week ≈ $7.00")
    }

    @Test func theLogIsPrivateAndHoldsNoContent() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "stardive-usage-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        let log = UsageLog(url: url)
        var meter = UsageMeter()
        let recordMaybe = meter.record(try results()[0], steps: 2, at: Date(timeIntervalSince1970: 1_800_000_000))
        let record = try #require(recordMaybe)
        try log.append(record)
        try log.append(record)
        #expect(log.records().count == 2)
        #expect(log.records().first == record)
        #expect(try FileManager.default.attributesOfItem(atPath: log.url.path)[.posixPermissions] as? Int == 0o600)
        let text = try String(contentsOf: log.url, encoding: .utf8)
        #expect(!text.contains("\"one\""))
        #expect(text.contains("\"cache_write_1h\":13313"))
        try log.reset()
        #expect(log.records().isEmpty)
    }

    @Test func aHeavySessionStartIsFlagged() throws {
        var meter = UsageMeter()
        let lines = try results()
        let made = meter.record(lines[0], steps: 0, at: Date())
        let first = try #require(made)
        #expect(meter.recorded == 1)
        #expect(UsageGuard.heavyStart(first) == nil)
        var heavy = first
        heavy.tokens.cacheWrite1h = 193_557
        #expect(UsageGuard.heavyStart(heavy) == "heavy session start: 193.6k tokens cached")
        // The user's heaviest real first turn: 24 steps of screenshots, nothing extra loaded.
        var long = first
        (long.tokens.cacheWrite1h, long.steps) = (85_956, 24)
        #expect(UsageGuard.heavyStart(long) == nil)
        _ = meter.record(lines[1], steps: 0, at: Date())
        #expect(meter.recorded == 2)
    }

    @Test func theCostLineSitsUnderItsTurn() {
        var h = ChatHistory()
        let t0 = Date(timeIntervalSince1970: 0)
        h.cost("≈ $0.04")
        #expect(h.isEmpty)
        h.userSaid("open safari", at: t0)
        h.stardiveSaid("Opened.", at: t0)
        h.cost("≈ $0.04 · 12.3k in / 820 out")
        #expect(h.entries.last?.note == "≈ $0.04 · 12.3k in / 820 out")
        #expect(h.entries.first?.note == nil)
    }
}
