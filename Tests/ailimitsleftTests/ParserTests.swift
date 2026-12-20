import Foundation
import Testing
@testable import ailimitsleft

/// Made-up log lines in the shape each tool writes. No real data.
private func data(_ lines: [String]) -> Data { Data((lines.joined(separator: "\n") + "\n").utf8) }

@Suite struct ParserTests {
    @Test func claudeReadsUsageAndSkipsSynthetic() {
        var s = ParseState()
        UsageScanner.parseClaude(data([
            #"{"timestamp":"2026-01-01T10:00:00.000Z","requestId":"r1","message":{"id":"m1","model":"claude-opus-5-5","usage":{"input_tokens":10,"output_tokens":20,"cache_read_input_tokens":30,"cache_creation":{"ephemeral_5m_input_tokens":40,"ephemeral_1h_input_tokens":50}}}}"#,
            #"{"timestamp":"2026-01-01T10:01:00Z","message":{"model":"<synthetic>","usage":{"input_tokens":1,"output_tokens":1}}}"#,
            #"{"type":"user","message":"no usage here"}"#,
        ]), &s)
        #expect(s.records.count == 1)
        let r = s.records[0]
        #expect(r.key == "m1|r1")
        #expect((r.input, r.output, r.cacheRead, r.cacheWrite, r.cacheWrite1h) == (10, 20, 30, 40, 50))
    }

    @Test func codexPrefersPerCallRecords() {
        var s = ParseState()
        UsageScanner.parseCodex(data([
            #"{"timestamp":"2026-01-01T10:00:00Z","type":"turn_context","payload":{"model":"gpt-6"}}"#,
            #"{"timestamp":"2026-01-01T10:00:01Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":100,"cached_input_tokens":40,"output_tokens":10}}}}"#,
            #"{"timestamp":"2026-01-01T10:00:02Z","type":"token_usage_record","payload":{"model":"gpt-6.3-astra","response_id":"x1","usage":{"input_tokens":100,"cached_input_tokens":40,"output_tokens":10}}}"#,
        ]), &s)
        #expect(s.result.count == 1)
        #expect(s.result[0].model == "gpt-6.3-astra")
        #expect((s.result[0].input, s.result[0].cacheRead) == (60, 40))
    }

    @Test func codexAddsUpRunningTotalGrowth() {
        var s = ParseState()
        UsageScanner.parseCodex(data([
            #"{"timestamp":"2026-01-01T10:00:00Z","type":"turn_context","payload":{"model":"gpt-6"}}"#,
            #"{"timestamp":"2026-01-01T10:00:01Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":100,"cached_input_tokens":40,"output_tokens":10}}}}"#,
            #"{"timestamp":"2026-01-01T10:00:02Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":100,"cached_input_tokens":40,"output_tokens":10}}}}"#,
            #"{"timestamp":"2026-01-01T10:00:03Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":250,"cached_input_tokens":90,"output_tokens":25}}}}"#,
        ]), &s)
        #expect(s.result.map(\.total) == [110, 165])
    }

    @Test func antigravityUsesLastModelForCompaction() {
        var s = ParseState()
        UsageScanner.parseAntigravity(data([
            #"{"created_at":"2026-01-01T10:00:00Z","model":"gemini-4-neon","step_index":1,"input_tokens":5,"output_tokens":6}"#,
            #"{"created_at":"2026-01-01T10:01:00Z","step_index":2,"input_tokens":7,"output_tokens":8}"#,
        ]), &s)
        #expect(s.records.map(\.model) == ["gemini-4-neon", "gemini-4-neon"])
        #expect(s.records.map(\.key) == ["1", "2"])
    }
}

@Suite struct IncrementalReadTests {
    let line1 = #"{"timestamp":"2026-01-01T10:00:00Z","requestId":"a","message":{"id":"1","model":"claude-opus-5-5","usage":{"input_tokens":1,"output_tokens":1}}}"#
    let line2 = #"{"timestamp":"2026-01-01T10:01:00Z","requestId":"b","message":{"id":"2","model":"claude-opus-5-5","usage":{"input_tokens":2,"output_tokens":2}}}"#

    func temp() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("ailimitsleft-test-\(UUID().uuidString).jsonl")
    }

    func read(_ url: URL, old: UsageScanner.Cached?) -> UsageScanner.Cached? {
        // A fresh URL, as the scanner gets on every scan: a URL keeps its file size cached.
        let v = try! URL(fileURLWithPath: url.path).resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        return UsageScanner.read(url, tool: .claude, mtime: v.contentModificationDate!, size: v.fileSize!, old: old)
    }

    @Test func grownFileIsParsedFromWhereItStopped() throws {
        let url = temp()
        defer { try? FileManager.default.removeItem(at: url) }
        // The second line has no line break yet: it counts now but is not kept in the state.
        try Data((line1 + "\n" + line2).utf8).write(to: url)
        let first = try #require(read(url, old: nil))
        #expect(first.records.count == 2)
        #expect(first.state.records.count == 1)
        #expect(first.state.offset == line1.utf8.count + 1)

        let h = try FileHandle(forWritingTo: url)
        try h.seekToEnd()
        try h.write(contentsOf: Data("\n".utf8))
        try h.close()
        let second = try #require(read(url, old: first))
        #expect(second.records.map(\.key) == ["1|a", "2|b"])
        #expect(second.state.offset == second.size)
    }

    @Test func replacedFileIsParsedAgain() throws {
        let url = temp()
        defer { try? FileManager.default.removeItem(at: url) }
        try Data((line1 + "\n").utf8).write(to: url)
        let first = try #require(read(url, old: nil))
        try Data((line2 + "\n" + line2 + "\n").utf8).write(to: url)
        let second = try #require(read(url, old: first))
        #expect(second.records.map(\.key) == ["2|b", "2|b"])
    }
}

@Suite struct LimitTests {
    let t0 = ISO8601DateFormatter().date(from: "2026-01-01T10:20:00Z")!
    func rec(_ minutes: Double) -> UsageRecord { UsageRecord(date: t0.addingTimeInterval(minutes * 60), model: "x", output: 1) }

    @Test func windowStartsAtFirstCallRoundedToTheHour() throws {
        let recs = [rec(0), rec(60), rec(200)]
        let w = try #require(Limits.activeWindow(recs, length: 5 * 3600, now: t0.addingTimeInterval(4 * 3600)))
        #expect(w.start == t0.addingTimeInterval(-20 * 60))
        #expect(w.end == w.start.addingTimeInterval(5 * 3600))
    }

    @Test func nextCallAfterTheEndStartsANewWindow() throws {
        let recs = [rec(0), rec(6 * 60)]
        let w = try #require(Limits.activeWindow(recs, length: 5 * 3600, now: t0.addingTimeInterval(7 * 3600)))
        #expect(w.start == t0.addingTimeInterval(6 * 3600 - 20 * 60))
        #expect(Limits.activeWindow(recs, length: 5 * 3600, now: t0.addingTimeInterval(12 * 3600)) == nil)
    }

    /// $20 of made-up usage (1M output tokens at the default Opus 5.5 price).
    func paid(_ minutes: Double) -> UsageRecord {
        UsageRecord(date: t0.addingTimeInterval(minutes * 60), model: "claude-opus-5-5", output: 1_000_000)
    }

    @Test func liveFileIsRead() throws {
        let l = try #require(Limits.parseLive(Data(#"{"saved":1767262800.5,"rate_limits":{"five_hour":{"used_percentage":1.5,"resets_at":1767276000},"seven_day":{"used_percentage":11,"resets_at":1767800000}}}"#.utf8)))
        #expect(l.fiveHour?.usedPercent == 1.5)
        #expect(l.weekly?.resetsAt == Date(timeIntervalSince1970: 1767800000))
        #expect(l.savedAt == Date(timeIntervalSince1970: 1767262800.5))
        #expect(Limits.parseLive(Data(#"{"saved":1,"rate_limits":{}}"#.utf8)) == nil)
    }

    @Test func liveNumbersWinAndLaterCallsAddAtTheSameRate() throws {
        // Snapshot: $20 so far is 10% of the week. Another $20 after it should make about 20%.
        let live = Limits.Live(fiveHour: nil,
                               weekly: LimitWindow(usedPercent: 10, resetsAt: t0.addingTimeInterval(5 * 86400)),
                               savedAt: t0.addingTimeInterval(5 * 60))
        let l = Limits.localEstimate(for: .claude, records: [paid(0), paid(30)], prices: PriceBook(Prices.defaults),
                                     budgets: [:], live: live, now: t0.addingTimeInterval(3600))
        #expect(l.plan == "Live")
        let week = try #require(l.weekly)
        #expect(abs(week.usedPercent - 20) < 0.001)
        #expect(week.resetsAt == t0.addingTimeInterval(5 * 86400))
    }

    @Test func afterAResetTheWeekKeepsTheRealRhythm() throws {
        let resets = t0.addingTimeInterval(-86400)
        let live = Limits.Live(fiveHour: nil, weekly: LimitWindow(usedPercent: 50, resetsAt: resets),
                               savedAt: t0.addingTimeInterval(-2 * 86400))
        let l = Limits.localEstimate(for: .claude, records: [paid(0)], prices: PriceBook(Prices.defaults),
                                     budgets: [:], live: live, now: t0.addingTimeInterval(3600))
        #expect(l.plan == "Local est.")
        #expect(l.weekly?.resetsAt == resets.addingTimeInterval(7 * 86400))
    }

    @Test func fixedWindowLinesUpWithTheAnchor() {
        let week: TimeInterval = 7 * 86400
        let w = Limits.fixedWindow(anchor: t0, length: week, now: t0.addingTimeInterval(-86400))
        #expect(w.end == t0)
        let later = Limits.fixedWindow(anchor: t0, length: week, now: t0.addingTimeInterval(8 * 86400))
        #expect(later.start == t0.addingTimeInterval(week))
    }
}

@Suite struct ConfigTests {
    @Test func brokenFileIsKeptAndWarned() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ailimitsleft-test-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let broken = Data(#"{"a": {"fiveHourUSD": 1, "weeklyUSD": }"#.utf8)
        try broken.write(to: url)
        let l = ConfigFile.load(url, defaults: ["a": LocalBudget(fiveHourUSD: 5, weeklyUSD: 6)])
        #expect(l.warning != nil)
        #expect(l.table["a"]?.fiveHourUSD == 5)
        #expect(try Data(contentsOf: url) == broken)
    }

    @Test func missingFileGetsDefaultsAndReadsWeeklyReset() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ailimitsleft-test-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        _ = ConfigFile.load(url, defaults: ["a": LocalBudget(fiveHourUSD: 5, weeklyUSD: 6)])
        #expect(FileManager.default.fileExists(atPath: url.path))
        try Data(#"{"a": {"fiveHourUSD": 1, "weeklyUSD": 2, "weeklyResetAt": "2026-01-08T10:00:00+01:00"}}"#.utf8).write(to: url)
        let l = ConfigFile.load(url, defaults: [String: LocalBudget]())
        #expect(l.warning == nil)
        #expect(l.table["a"]?.weeklyResetAt == ISO8601DateFormatter().date(from: "2026-01-08T09:00:00Z"))
    }

    @Test func longestPricePrefixWins() {
        let book = PriceBook(Prices.defaults)
        #expect(book.price("claude-opus-5-5-20261101")?.input == 4.00)
        #expect(book.price("claude-opus-4")?.input == 5.00)
        #expect(book.price("unknown-model") == nil)
    }
}
