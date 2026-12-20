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

/// A log file seen in the last scan.
struct LogFile {
    var url: URL
    var mtime: Date
    var size: Int
}

/// What a parser keeps for one file between scans, so a file that only grew is parsed from where it stopped.
struct ParseState {
    var offset = 0                      // bytes parsed so far, always just after a line break
    var records: [UsageRecord] = []
    var fallback: [UsageRecord] = []    // Codex: records from the running total, used only if the file has no per call records
    var model: String?                  // last model seen (Codex, Antigravity)
    var prev: [String: Int] = [:]       // Codex: last running total
    var result: [UsageRecord] { records.isEmpty ? fallback : records }
}

/// Reads local log files of the three tools. Keeps a per-file cache so that only changed files are parsed again,
/// and a file that only grew is parsed only from where the last scan stopped.
/// Not thread safe on purpose: the app only uses it from one serial queue.
final class UsageScanner: @unchecked Sendable {
    struct Cached {
        var mtime: Date
        var size: Int
        var head: Data              // first bytes of the file, to notice when it was replaced instead of grown
        var state: ParseState
        var records: [UsageRecord]  // state.result plus a last line that was still being written, if any
    }
    private var caches: [Tool: [String: Cached]] = [:]
    /// Files found in the last scan of each tool, newest first.
    private(set) var files: [Tool: [LogFile]] = [:]
    static let window: TimeInterval = 31 * 86400
    private static let headLength = 256

    func scan(_ tool: Tool) -> [UsageRecord] {
        let urls: [URL]
        switch tool {
        case .claude, .claudeSecond:
            urls = Self.jsonlFiles(under: tool.claudeConfigDir!.appendingPathComponent("projects"))
        case .codex:
            urls = Self.jsonlFiles(under: AppPaths.home.appendingPathComponent(".codex/sessions"))
        case .antigravity:
            urls = ["antigravity", "antigravity-cli"].flatMap {
                Self.jsonlFiles(under: AppPaths.home.appendingPathComponent(".gemini/\($0)/brain"))
                    .filter { $0.lastPathComponent == "transcript_full.jsonl" }
            }
        }

        let old = caches[tool] ?? [:]
        var fresh: [String: Cached] = [:]
        var found: [LogFile] = []
        defer {   // files that are gone or too old drop out of the cache
            caches[tool] = fresh
            files[tool] = found.sorted { $0.mtime > $1.mtime }
        }
        var all: [UsageRecord] = []
        for url in urls {
            guard let attrs = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
                  let mtime = attrs.contentModificationDate, let size = attrs.fileSize else { continue }
            found.append(LogFile(url: url, mtime: mtime, size: size))
            if let c = old[url.path], c.mtime == mtime, c.size == size {
                fresh[url.path] = c
                all += c.records
                continue
            }
            guard let c = autoreleasepool(invoking: { Self.read(url, tool: tool, mtime: mtime, size: size, old: old[url.path]) })
            else { continue }
            fresh[url.path] = c
            all += c.records
        }

        // The same call can be written more than once (resumed or forked sessions, or copies with zero usage).
        // Keep one copy per key: the one with the most tokens.
        let cutoff = Date().addingTimeInterval(-Self.window)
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

    /// Parses one log file. If it only grew since the last scan (same first bytes, bigger size),
    /// only the new bytes are read and parsed, on top of the state kept from last time.
    static func read(_ url: URL, tool: Tool, mtime: Date, size: Int, old: Cached?) -> Cached? {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        guard let head = try? fh.read(upToCount: headLength) ?? Data() else { return nil }

        var state = ParseState()
        if let old, size > old.size, !old.head.isEmpty, head.prefix(old.head.count) == old.head {
            state = old.state
        }
        let chunk: Data
        if state.offset == 0 {
            guard let d = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
            chunk = d
        } else {
            guard (try? fh.seek(toOffset: UInt64(state.offset))) != nil,
                  let d = try? fh.readToEnd() ?? Data() else { return nil }
            chunk = d
        }

        // Parse only whole lines into the kept state. A last line without a line break may still be
        // being written: parse it into a throwaway copy, so it counts now and is parsed for real next time.
        let cut = chunk.lastIndex(of: 0x0A).map { $0 - chunk.startIndex + 1 } ?? 0
        parse(chunk.prefix(cut), tool: tool, url: url, into: &state)
        state.offset += cut
        var records = state.result
        if cut < chunk.count {
            var tmp = state
            parse(chunk.dropFirst(cut), tool: tool, url: url, into: &tmp)
            records = tmp.result
        }
        return Cached(mtime: mtime, size: size, head: head, state: state, records: records)
    }

    private static func parse(_ data: Data, tool: Tool, url: URL, into s: inout ParseState) {
        switch tool {
        case .claude, .claudeSecond:
            parseClaude(data, &s)
        case .codex:
            parseCodex(data, &s)
        case .antigravity:
            let from = s.records.count
            parseAntigravity(data, &s)
            // The step index is only unique inside one conversation.
            let conv = url.pathComponents.dropLast(3).last ?? url.path
            for i in from..<s.records.count { s.records[i].key = conv + "#" + (s.records[i].key ?? "\(i)") }
        }
    }

    private static func jsonlFiles(under root: URL) -> [URL] {
        let cutoff = Date().addingTimeInterval(-window)
        guard let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]) else { return [] }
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
    static func parseClaude(_ data: Data, _ s: inout ParseState) {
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
            s.records.append(r)
        }
    }

    /// ~/.codex/sessions/**/*.jsonl
    /// Newer logs write one token_usage_record per model call, including the compaction call that the
    /// running total misses: those are used when present. Older logs only have token_count events with
    /// a running total: then we add up its growth.
    static func parseCodex(_ data: Data, _ s: inout ParseState) {
        lines(data, containing: "\"token_usage_record\"", "\"token_count\"", "\"turn_context\"") { (o: [String: Any]) in
            guard let p = o["payload"] as? [String: Any] else { return }
            if o["type"] as? String == "token_usage_record" {
                guard let u = p["usage"] as? [String: Any], let d = date(o["timestamp"]) else { return }
                var r = UsageRecord(date: d, model: p["model"] as? String ?? "gpt-6")
                r.key = p["response_id"] as? String
                r.cacheRead = int(u["cached_input_tokens"])
                r.cacheWrite = int(u["cache_write_input_tokens"])
                r.input = max(0, int(u["input_tokens"]) - r.cacheRead - r.cacheWrite)
                r.output = int(u["output_tokens"])
                s.records.append(r)
                s.fallback = []   // not needed any more
                return
            }
            guard s.records.isEmpty else { return }
            if o["type"] as? String == "turn_context", let m = p["model"] as? String { s.model = m; return }
            guard p["type"] as? String == "token_count",
                  let info = p["info"] as? [String: Any],
                  let t = info["total_token_usage"] as? [String: Any],
                  let d = date(o["timestamp"]) else { return }
            let cur = ["in": int(t["input_tokens"]), "cached": int(t["cached_input_tokens"]),
                       "write": int(t["cache_write_input_tokens"]), "out": int(t["output_tokens"])]
            var delta = cur
            if !s.prev.isEmpty && cur["in"]! >= s.prev["in"]! {
                for k in cur.keys { delta[k] = max(0, cur[k]! - s.prev[k, default: 0]) }
            }
            s.prev = cur
            if delta.values.allSatisfy({ $0 == 0 }) { return }
            var r = UsageRecord(date: d, model: s.model ?? "gpt-6")
            r.cacheRead = delta["cached"]!
            r.cacheWrite = delta["write"]!
            r.input = max(0, delta["in"]! - r.cacheRead - r.cacheWrite)
            r.output = delta["out"]!
            s.fallback.append(r)
        }
    }

    /// ~/.gemini/antigravity*/brain/<conversation>/.system_generated/logs/transcript_full.jsonl
    static func parseAntigravity(_ data: Data, _ s: inout ParseState) {
        lines(data, containing: "\"output_tokens\"") { (o: [String: Any]) in
            // Compaction (CHECKPOINT) steps have token counts but no model: use the last model seen.
            if let m = o["model"] as? String { s.model = m }
            guard o["output_tokens"] != nil, let model = s.model, let d = date(o["created_at"]) else { return }
            var r = UsageRecord(date: d, model: model)
            r.key = o["step_index"].map { "\($0)" }
            r.input = int(o["input_tokens"])
            r.cacheRead = int(o["cache_read_tokens"])
            r.output = int(o["output_tokens"])
            s.records.append(r)
        }
    }

    static func totals(_ recs: [UsageRecord], from start: Date, prices: PriceBook) -> Totals {
        var t = Totals()
        for r in recs where r.date >= start {
            t.tokens += r.total
            if let c = prices.cost(r) { t.cost += c } else { t.unpricedTokens += r.total }
        }
        return t
    }
}
