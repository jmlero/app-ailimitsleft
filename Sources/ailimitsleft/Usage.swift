import Foundation

enum Tool: String, CaseIterable, Identifiable {
    case claude = "Claude Code"
    case claudeSecond = "Claude (2nd)"
    case codex = "Codex"
    case antigravity = "Antigravity"
    var id: String { rawValue }
    var short: String {
        switch self { case .claude: "C"; case .claudeSecond: "C2"; case .codex: "X"; case .antigravity: "G" }
    }

    var isClaude: Bool { self == .claude || self == .claudeSecond }

    /// Tools shown in the app. The second Claude account only once ~/.claude-personal exists.
    static var active: [Tool] {
        allCases.filter { $0 != .claudeSecond || FileManager.default.fileExists(atPath: $0.claudeConfigDir!.path) }
    }

    /// Claude Code config folder for this account (CLAUDE_CONFIG_DIR).
    var claudeConfigDir: URL? {
        switch self {
        case .claude: AppPaths.home.appendingPathComponent(".claude")
        case .claudeSecond: AppPaths.home.appendingPathComponent(".claude-personal")
        default: nil
        }
    }
}

/// One model call, as read from a local log file.
struct UsageRecord {
    var key: String?            // for de-duplication across files (Claude)
    var date: Date
    var model: String
    var input = 0               // not cached input
    var output = 0
    var cacheRead = 0
    var cacheWrite = 0          // 5 minute (or unknown) cache write
    var cacheWrite1h = 0
    var total: Int { input + output + cacheRead + cacheWrite + cacheWrite1h }

    func cost(_ prices: [String: Price]) -> Double? {
        guard let p = Prices.lookup(model, in: prices) else { return nil }
        let c = Double(input) * p.input + Double(output) * p.output + Double(cacheRead) * p.cacheRead
            + Double(cacheWrite) * p.cacheWrite + Double(cacheWrite1h) * (p.cacheWrite1h ?? p.cacheWrite)
        return c / 1_000_000
    }
}

struct Totals {
    var tokens = 0
    var cost = 0.0
    var unpricedTokens = 0
    static func + (a: Totals, b: Totals) -> Totals {
        Totals(tokens: a.tokens + b.tokens, cost: a.cost + b.cost, unpricedTokens: a.unpricedTokens + b.unpricedTokens)
    }
}

enum Period: String, CaseIterable, Identifiable {
    case today = "Today", week = "7 days", month = "30 days"
    var id: String { rawValue }
    var start: Date {
        let today = Calendar.current.startOfDay(for: Date())
        switch self {
        case .today: return today
        case .week: return Calendar.current.date(byAdding: .day, value: -6, to: today)!
        case .month: return Calendar.current.date(byAdding: .day, value: -29, to: today)!
        }
    }
}

/// Reads local log files of the three tools. Keeps a per-file cache so that only changed files are parsed again.
/// Not thread safe on purpose: the app only uses it from one serial queue.
final class UsageScanner: @unchecked Sendable {
    private struct Cached { var mtime: Date; var size: Int; var records: [UsageRecord] }
    private var caches: [Tool: [String: Cached]] = [:]
    private let window: TimeInterval = 31 * 86400

    func scan(_ tool: Tool) -> [UsageRecord] {
        let files: [URL]
        let parser: (Data) -> [UsageRecord]
        switch tool {
        case .claude, .claudeSecond:
            files = jsonlFiles(under: tool.claudeConfigDir!.appendingPathComponent("projects"))
            parser = Self.parseClaude
        case .codex:
            files = jsonlFiles(under: AppPaths.home.appendingPathComponent(".codex/sessions"))
            parser = Self.parseCodex
        case .antigravity:
            files = ["antigravity", "antigravity-cli"].flatMap {
                jsonlFiles(under: AppPaths.home.appendingPathComponent(".gemini/\($0)/brain"))
                    .filter { $0.lastPathComponent == "transcript_full.jsonl" }
            }
            parser = Self.parseAntigravity
        }

        let old = caches[tool] ?? [:]
        var fresh: [String: Cached] = [:]
        defer { caches[tool] = fresh }   // files that are gone or too old drop out of the cache
        var all: [UsageRecord] = []
        for url in files {
            guard let attrs = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
                  let mtime = attrs.contentModificationDate, let size = attrs.fileSize else { continue }
            if let c = old[url.path], c.mtime == mtime, c.size == size {
                fresh[url.path] = c
                all += c.records
                continue
            }
            let recs: [UsageRecord]? = autoreleasepool {
                guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
                var parsed = parser(data)
                if tool == .antigravity {   // step index is only unique inside one conversation
                    let conv = url.pathComponents.dropLast(3).last ?? url.path
                    for i in parsed.indices { parsed[i].key = conv + "#" + (parsed[i].key ?? "\(i)") }
                }
                return parsed
            }
            guard let recs else { continue }
            fresh[url.path] = Cached(mtime: mtime, size: size, records: recs)
            all += recs
        }

        // The same call can be written more than once (resumed or forked sessions, or copies with zero usage).
        // Keep one copy per key: the one with the most tokens.
        let cutoff = Date().addingTimeInterval(-window)
        var out: [UsageRecord] = []
        var index: [String: Int] = [:]
        for r in all where r.date >= cutoff {
            guard let k = r.key else { out.append(r); continue }
            if let i = index[k] {
                if r.total > out[i].total { out[i] = r }
            } else {
                index[k] = out.count
                out.append(r)
            }
        }
        return out
    }

    private func jsonlFiles(under root: URL) -> [URL] {
        let cutoff = Date().addingTimeInterval(-window)
        guard let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey]) else { return [] }
        var out: [URL] = []
        for case let url as URL in e where url.pathExtension == "jsonl" {
            if let m = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate, m >= cutoff {
                out.append(url)
            }
        }
        return out
    }

    // MARK: - Parsers

    private static func lines(_ data: Data, containing needles: String..., body: ([String: Any]) -> Void) {
        let ns = needles.map { Data($0.utf8) }
        data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
            guard let base = buf.baseAddress else { return }
            var start = 0
            let count = buf.count
            while start < count {
                var end = start
                while end < count && buf[end] != 0x0A { end += 1 }
                if end > start {
                    let line = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base + start), count: end - start, deallocator: .none)
                    if ns.contains(where: { line.range(of: $0) != nil }),
                       let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] {
                        body(obj)
                    }
                }
                start = end + 1
            }
        }
    }

    private static let isoFrac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f
    }()
    private static let iso = ISO8601DateFormatter()
    static func date(_ s: Any?) -> Date? {
        guard let s = s as? String else { return nil }
        return isoFrac.date(from: s) ?? iso.date(from: s)
    }

    static func int(_ v: Any?) -> Int { (v as? NSNumber)?.intValue ?? Int(v as? String ?? "") ?? 0 }

    /// ~/.claude/projects/**/*.jsonl: assistant lines carry message.usage.
    static func parseClaude(_ data: Data) -> [UsageRecord] {
        var out: [UsageRecord] = []
        lines(data, containing: "\"output_tokens\"") { (o: [String: Any]) in
            guard let msg = o["message"] as? [String: Any], let u = msg["usage"] as? [String: Any],
                  let model = msg["model"] as? String, model != "<synthetic>",
                  let d = date(o["timestamp"]) else { return }
            var r = UsageRecord(date: d, model: model)
            r.key = "\(msg["id"] as? String ?? "")|\(o["requestId"] as? String ?? "")"
            if r.key == "|" { r.key = nil }
            r.input = int(u["input_tokens"])
            r.output = int(u["output_tokens"])
            r.cacheRead = int(u["cache_read_input_tokens"])
            if let cc = u["cache_creation"] as? [String: Any] {
                r.cacheWrite = int(cc["ephemeral_5m_input_tokens"])
                r.cacheWrite1h = int(cc["ephemeral_1h_input_tokens"])
            } else {
                r.cacheWrite = int(u["cache_creation_input_tokens"])
            }
            out.append(r)
        }
        return out
    }

    /// ~/.codex/sessions/**/*.jsonl: token_count events carry a running total; we add up the growth.
    static func parseCodex(_ data: Data) -> [UsageRecord] {
        // Newer Codex logs write one token_usage_record per model call, including the compaction call
        // that the running total misses. Use those when present.
        var perCall: [UsageRecord] = []
        lines(data, containing: "\"token_usage_record\"") { (o: [String: Any]) in
            guard o["type"] as? String == "token_usage_record",
                  let p = o["payload"] as? [String: Any], let u = p["usage"] as? [String: Any],
                  let d = date(o["timestamp"]) else { return }
            var r = UsageRecord(date: d, model: p["model"] as? String ?? "gpt-6")
            r.key = p["response_id"] as? String
            r.cacheRead = int(u["cached_input_tokens"])
            r.cacheWrite = int(u["cache_write_input_tokens"])
            r.input = max(0, int(u["input_tokens"]) - r.cacheRead - r.cacheWrite)
            r.output = int(u["output_tokens"])
            perCall.append(r)
        }
        if !perCall.isEmpty { return perCall }

        // Older logs: add up the growth of the running total between token_count events.
        var out: [UsageRecord] = []
        var model = "gpt-6"
        var prev: [String: Int] = [:]
        lines(data, containing: "\"token_count\"", "\"turn_context\"") { (o: [String: Any]) in
            guard let p = o["payload"] as? [String: Any] else { return }
            if o["type"] as? String == "turn_context", let m = p["model"] as? String { model = m; return }
            guard p["type"] as? String == "token_count",
                  let info = p["info"] as? [String: Any],
                  let t = info["total_token_usage"] as? [String: Any],
                  let d = date(o["timestamp"]) else { return }
            let cur = ["in": int(t["input_tokens"]), "cached": int(t["cached_input_tokens"]),
                       "write": int(t["cache_write_input_tokens"]), "out": int(t["output_tokens"])]
            var delta = cur
            if !prev.isEmpty && cur["in"]! >= prev["in"]! {
                for k in cur.keys { delta[k] = max(0, cur[k]! - prev[k, default: 0]) }
            }
            prev = cur
            if delta.values.allSatisfy({ $0 == 0 }) { return }
            var r = UsageRecord(date: d, model: model)
            r.cacheRead = delta["cached"]!
            r.cacheWrite = delta["write"]!
            r.input = max(0, delta["in"]! - r.cacheRead - r.cacheWrite)
            r.output = delta["out"]!
            out.append(r)
        }
        return out
    }

    /// ~/.gemini/antigravity*/brain/<conversation>/.system_generated/logs/transcript_full.jsonl
    static func parseAntigravity(_ data: Data) -> [UsageRecord] {
        var out: [UsageRecord] = []
        var lastModel: String?
        lines(data, containing: "\"output_tokens\"") { (o: [String: Any]) in
            // Compaction (CHECKPOINT) steps have token counts but no model: use the last model seen.
            if let m = o["model"] as? String { lastModel = m }
            guard o["output_tokens"] != nil, let model = lastModel, let d = date(o["created_at"]) else { return }
            var r = UsageRecord(date: d, model: model)
            r.key = o["step_index"].map { "\($0)" }
            r.input = int(o["input_tokens"])
            r.cacheRead = int(o["cache_read_tokens"])
            r.output = int(o["output_tokens"])
            out.append(r)
        }
        return out
    }

    static func totals(_ recs: [UsageRecord], from start: Date, prices: [String: Price]) -> Totals {
        var t = Totals()
        for r in recs where r.date >= start {
            t.tokens += r.total
            if let c = r.cost(prices) { t.cost += c } else { t.unpricedTokens += r.total }
        }
        return t
    }
}
