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
    /// Set when the numbers come from the tool itself at `fetchedAt`, like "As of the last Codex session".
    var asOf: String?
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

    /// Reads the last rate limits Codex wrote. `files` are the Codex session logs from the scanner, newest first.
    static func codex(files: [LogFile]) throws -> ToolLimits {
        if let l = codexFromLogs(files) { return l }
        throw LimitsError.message("No Codex session in the last 31 days")
    }

    static func codexFromLogs(_ files: [LogFile]) -> ToolLimits? {
        let recent = files.prefix(20)
        if let newest = recent.first {
            let cached = codexLock.withLock { codexCache }
            if let c = cached, c.path == newest.url.path, c.mtime == newest.mtime, c.size == newest.size {
                return c.limits
            }
        }
        let needle = Data("\"primary\":{".utf8)
        for url in recent.map(\.url) {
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
                                l.asOf = "As of the last Codex session"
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
                    codexLock.withLock { codexCache = (newest.url.path, newest.mtime, newest.size, found) }
                }
                return found
            }
        }
        return nil
    }

    // MARK: Claude (real limits from the status line, 100% offline)

    /// The real limits Claude Code last passed to its status line, saved by `scripts/claude-statusline.sh`
    /// in the app's own folder. Claude Code hands them over itself: no network call, no login data.
    struct Live {
        var fiveHour: LimitWindow?
        var weekly: LimitWindow?
        var savedAt: Date
    }

    static func liveFileURL(for tool: Tool) -> URL? {
        guard let dir = tool.claudeConfigDir else { return nil }
        var account = dir.lastPathComponent
        if account.hasPrefix(".") { account.removeFirst() }
        return AppPaths.support.appendingPathComponent("claude-limits-\(account).json")
    }

    static func claudeLive(for tool: Tool) -> Live? {
        guard let url = liveFileURL(for: tool), let data = try? Data(contentsOf: url) else { return nil }
        return parseLive(data)
    }

    static func parseLive(_ data: Data) -> Live? {
        guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rl = o["rate_limits"] as? [String: Any], let saved = epoch(o["saved"]) else { return nil }
        func window(_ key: String) -> LimitWindow? {
            guard let w = rl[key] as? [String: Any], let u = double(w["used_percentage"]) else { return nil }
            return LimitWindow(usedPercent: u, resetsAt: epoch(w["resets_at"]))
        }
        let l = Live(fiveHour: window("five_hour"), weekly: window("seven_day"), savedAt: saved)
        return l.fiveHour == nil && l.weekly == nil ? nil : l
    }

    // MARK: Local estimate (Claude and Antigravity, 100% offline)

    /// Estimates the 5 hour and weekly bars from local logs against a user-editable API-equivalent USD budget
    /// in `budgets.json`. Never touches the network or credentials.
    ///
    /// The windows work like Claude's: a window starts with the first call (rounded down to the hour)
    /// and everything in it resets at once when it ends. The next call after that starts a new window.
    ///
    /// With `live` (real Claude numbers from the status line) a window still running starts from the real %.
    /// Only calls logged after that snapshot are added, at the rate the snapshot itself shows (real % per USD),
    /// so the estimate corrects itself with every new snapshot. A window that has reset since starts again
    /// at the real reset time.
    static func localEstimate(
        for tool: Tool,
        records: [UsageRecord],
        prices: PriceBook,
        budgets: [String: LocalBudget],
        live: Live? = nil,
        now: Date = Date()
    ) -> ToolLimits {
        let budget = budgets[tool.rawValue] ?? LocalBudgets.defaultFor(tool)
        let sorted = records.sorted { $0.date < $1.date }

        func usage(from start: Date, to end: Date) -> (cost: Double, tokens: Int) {
            var cost = 0.0, tokens = 0
            for r in sorted where r.date >= start && r.date < end {
                cost += prices.cost(r) ?? 0
                tokens += r.total
            }
            return (cost, tokens)
        }

        func window(_ length: TimeInterval, budgetUSD: Double, anchor: Date?, real: LimitWindow?) -> (LimitWindow, cost: Double, tokens: Int, live: Bool) {
            if let real, let live, let resets = real.resetsAt {
                if resets > now {
                    // Still the window the snapshot saw. A call is logged just before Claude Code updates
                    // the status line, so a small slack keeps the last call from counting twice.
                    let start = resets.addingTimeInterval(-length)
                    let cut = live.savedAt.addingTimeInterval(60)
                    let before = usage(from: start, to: cut), after = usage(from: cut, to: now)
                    var pct = real.usedPercent
                    if after.cost > 0 {
                        let rate = pct >= 2 && before.cost > 0 ? before.cost / pct * 100 : budgetUSD
                        if rate > 0 { pct += after.cost / rate * 100 }
                    }
                    return (LimitWindow(usedPercent: min(pct, 100), resetsAt: resets),
                            before.cost + after.cost, before.tokens + after.tokens, true)
                }
                // Reset since the snapshot: the week keeps its real rhythm, a new 5h window starts with the next call.
                let w = length > 6 * 3600
                    ? fixedWindow(anchor: resets, length: length, now: now)
                    : activeWindow(sorted.filter { $0.date >= resets }, length: length, now: now)
                return measure(w, budgetUSD: budgetUSD)
            }
            let w = anchor.map { fixedWindow(anchor: $0, length: length, now: now) } ?? activeWindow(sorted, length: length, now: now)
            return measure(w, budgetUSD: budgetUSD)
        }

        func measure(_ w: (start: Date, end: Date)?, budgetUSD: Double) -> (LimitWindow, cost: Double, tokens: Int, live: Bool) {
            guard let w else { return (LimitWindow(usedPercent: 0, resetsAt: nil), 0, 0, false) }
            let u = usage(from: w.start, to: w.end)
            let pct = budgetUSD > 0 ? min(u.cost / budgetUSD * 100, 100) : 0
            return (LimitWindow(usedPercent: pct, resetsAt: w.end), u.cost, u.tokens, false)
        }

        let five = window(5 * 3600, budgetUSD: budget.fiveHourUSD, anchor: nil, real: live?.fiveHour)
        let week = window(7 * 86400, budgetUSD: budget.weeklyUSD, anchor: budget.weeklyResetAt, real: live?.weekly)
        let isLive = five.live || week.live
        var l = ToolLimits(fiveHour: five.0, weekly: week.0, plan: isLive ? "Live" : "Local est.", fetchedAt: now)
        if isLive, let live {
            l.fetchedAt = live.savedAt
            l.asOf = "As of your last Claude Code message"
        }
        l.extra = "5h: \(Fmt.money(five.cost)) (\(Fmt.tokens(five.tokens))) · week: \(Fmt.money(week.cost)) (\(Fmt.tokens(week.tokens)))"
        return l
    }

    /// Fixed slots of `length` lined up with one known reset time (before or after `now`).
    static func fixedWindow(anchor: Date, length: TimeInterval, now: Date) -> (start: Date, end: Date) {
        let k = (now.timeIntervalSince(anchor) / length).rounded(.down)
        let start = anchor.addingTimeInterval(k * length)
        return (start, start.addingTimeInterval(length))
    }

    /// The window running at `now`, or nil if there is none. `records` must be sorted by date.
    static func activeWindow(_ records: [UsageRecord], length: TimeInterval, now: Date) -> (start: Date, end: Date)? {
        var current: (start: Date, end: Date)?
        for r in records where r.date <= now {
            if let c = current, r.date < c.end { continue }
            let start = Calendar.current.dateInterval(of: .hour, for: r.date)?.start ?? r.date
            current = (start, start.addingTimeInterval(length))
        }
        guard let current, current.end > now else { return nil }
        return current
    }

    private static func double(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue }
    private static func epoch(_ v: Any?) -> Date? { double(v).map { Date(timeIntervalSince1970: $0) } }
}
