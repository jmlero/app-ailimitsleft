import Foundation

struct LimitWindow: Codable {
    var usedPercent: Double
    var resetsAt: Date?
    /// After the reset time has passed the window is empty again.
    var current: LimitWindow {
        if let r = resetsAt, r < Date() { return LimitWindow(usedPercent: 0, resetsAt: nil) }
        return self
    }
}

struct ToolLimits: Codable {
    var fiveHour: LimitWindow?
    var weekly: LimitWindow?
    var plan: String?
    var extra: String?          // a second line of detail
    var note: String?           // warning, if any
    var fetchedAt = Date()
}

enum LimitsError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self {
        case .message(let m): m
        }
    }
}

/// 100% local limit reader: zero network calls, zero Keychain/auth/CSRF reads, zero subprocesses.
enum Limits {
    // MARK: Codex (100% local from ~/.codex/sessions/**/*.jsonl)
    private static let codexLock = NSLock()
    private static var codexCache: (path: String, mtime: Date, size: Int, limits: ToolLimits)?

    static func codex() throws -> ToolLimits {
        if let l = codexFromLogs() { return l }
        throw LimitsError.message("No Codex session logs found yet")
    }

    static func codexFromLogs() -> ToolLimits? {
        let root = AppPaths.home.appendingPathComponent(".codex/sessions")
        guard let e = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]
        ) else { return nil }
        var files: [(URL, Date, Int)] = []
        for case let u as URL in e where u.pathExtension == "jsonl" {
            if let v = try? u.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
               let m = v.contentModificationDate, let s = v.fileSize {
                files.append((u, m, s))
            }
        }
        let recent = files.sorted(by: { $0.1 > $1.1 }).prefix(20)
        if let newest = recent.first {
            let cached = codexLock.withLock { codexCache }
            if let c = cached, c.path == newest.0.path, c.mtime == newest.1, c.size == newest.2 {
                return c.limits
            }
        }
        let needle = Data("\"primary\":{".utf8)
        for (url, _, _) in recent {
            let found: ToolLimits? = autoreleasepool {
                guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
                return data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) -> ToolLimits? in
                    guard let base = buf.baseAddress else { return nil }
                    var end = buf.count
                    while end > 0 {
                        var start = end - 1
                        while start > 0 && buf[start - 1] != 0x0A { start -= 1 }
                        var lineEnd = end
                        while lineEnd > start && (buf[lineEnd - 1] == 0x0A || buf[lineEnd - 1] == 0x0D) { lineEnd -= 1 }
                        if lineEnd > start {
                            let line = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base + start),
                                            count: lineEnd - start, deallocator: .none)
                            if line.range(of: needle) != nil,
                               let o = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                               let p = o["payload"] as? [String: Any],
                               let rl = p["rate_limits"] as? [String: Any],
                               (rl["limit_id"] as? String ?? "codex") == "codex" {
                                var l = ToolLimits()
                                for key in ["primary", "secondary"] {
                                    guard let w = rl[key] as? [String: Any], let u = double(w["used_percent"]) else { continue }
                                    let lw = LimitWindow(usedPercent: u, resetsAt: epoch(w["resets_at"]))
                                    let secs = double(w["window_minutes"]).map { $0 * 60 } ?? (key == "primary" ? 18000 : 604800)
                                    if secs <= 6 * 3600 { l.fiveHour = lw } else { l.weekly = lw }
                                }
                                l.plan = (rl["plan_type"] as? String)?.capitalized
                                l.fetchedAt = UsageScanner.date(o["timestamp"]) ?? Date()
                                return l
                            }
                        }
                        end = start > 0 ? start - 1 : 0
                    }
                    return nil
                }
            }
            if let found {
                if let newest = recent.first {
                    codexLock.withLock { codexCache = (newest.0.path, newest.1, newest.2, found) }
                }
                return found
            }
        }
        return nil
    }

    // MARK: Local rolling estimate (Claude & Antigravity, 100% offline)
    /// Estimates 5-hour and 7-day usage bars purely from local JSONL logs against a user-editable
    /// API-equivalent USD budget in `budgets.json`. Never touches the network or credentials.
    static func localEstimate(
        for tool: Tool,
        records: [UsageRecord],
        prices: [String: Price],
        budgets: [String: LocalBudget],
        now: Date = Date()
    ) -> ToolLimits {
        let budget = budgets[tool.rawValue] ?? LocalBudgets.defaultFor(tool)
        let fiveStart = now.addingTimeInterval(-5 * 3600)
        let weekStart = now.addingTimeInterval(-7 * 86400)

        var fiveCost = 0.0, fiveTokens = 0
        var weekCost = 0.0, weekTokens = 0
        var oldestFive: Date?
        var oldestWeek: Date?

        for r in records where r.date >= weekStart {
            let c = r.cost(prices) ?? 0
            weekCost += c
            weekTokens += r.total
            if oldestWeek == nil || r.date < oldestWeek! { oldestWeek = r.date }
            if r.date >= fiveStart {
                fiveCost += c
                fiveTokens += r.total
                if oldestFive == nil || r.date < oldestFive! { oldestFive = r.date }
            }
        }

        let fivePct = budget.fiveHourUSD > 0 ? min((fiveCost / budget.fiveHourUSD) * 100, 100) : 0
        let weekPct = budget.weeklyUSD > 0 ? min((weekCost / budget.weeklyUSD) * 100, 100) : 0

        let fiveWin = LimitWindow(
            usedPercent: fivePct,
            resetsAt: oldestFive?.addingTimeInterval(5 * 3600)
        )
        let weekWin = LimitWindow(
            usedPercent: weekPct,
            resetsAt: oldestWeek?.addingTimeInterval(7 * 86400)
        )

        var l = ToolLimits(fiveHour: fiveWin, weekly: weekWin, plan: "Local est.", fetchedAt: now)
        l.extra = "5h: \(Fmt.money(fiveCost)) (\(Fmt.tokens(fiveTokens))) · 7d: \(Fmt.money(weekCost)) (\(Fmt.tokens(weekTokens)))"
        return l
    }

    private static func double(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue }
    private static func epoch(_ v: Any?) -> Date? { double(v).map { Date(timeIntervalSince1970: $0) } }
}
