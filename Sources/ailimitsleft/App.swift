import SwiftUI

@main
struct MainApp: App {
    @StateObject private var store = Store()

    init() { Dump.runIfRequested() }

    var body: some Scene {
        MenuBarExtra {
            PanelView().environmentObject(store)
        } label: {
            Image(nsImage: store.menuIcon).accessibilityLabel(Text(store.menuTitle))
        }
        .menuBarExtraStyle(.window)
    }
}

// MARK: - Store

@MainActor
final class Store: ObservableObject {
    @Published var limits: [Tool: Result<ToolLimits, Error>] = [:] { didSet { updateIcon() } }
    @Published var totals: [Tool: [Period: Totals]] = [:]
    /// Tools shown, checked again on every refresh (the second Claude account can appear later).
    @Published private(set) var tools = Tool.active
    /// Problems with the user's own files, such as a typo in prices.json.
    @Published var warnings: [String] = []
    @Published var updatedAt: Date?
    @Published var loading = false
    @Published var scanning = false
    /// Built only when the limits change, not on every redraw of the menu bar.
    @Published private(set) var menuIcon = NSImage()
    @Published private(set) var menuTitle = ""
    private var iconValues: [Double?]?
    private var totalsAt = Date.distantPast

    private let scanner = UsageScanner()
    private let scanQueue = DispatchQueue(label: "scan", qos: .utility)
    private var timer: Timer?
    private var screenAsleep = false
    static let refreshEvery: TimeInterval = 10 * 60
    private static var cacheURL: URL { AppPaths.support.appendingPathComponent("limits-cache.json") }

    init() {
        // Show the last known values right away (also after a restart), until the first local scan finishes.
        if let data = try? Data(contentsOf: Self.cacheURL),
           let saved = try? JSONDecoder().decode([String: ToolLimits].self, from: data) {
            for t in tools {
                if var l = saved[t.rawValue] { l.note = nil; limits[t] = .success(l) }
            }
        }
        updateIcon()
        refresh(force: true)
        // Fire every 10 minutes with a large tolerance so macOS coalesces wakeups to save battery.
        // Paused while the display is asleep; wake notifications catch up when returning.
        timer = Timer.scheduledTimer(withTimeInterval: Self.refreshEvery, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.screenAsleep else { return }
                self.refreshIfOlder(than: Self.refreshEvery)
            }
        }
        timer?.tolerance = 120
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.screenAsleep = true }
        }
        nc.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.screenAsleep = false
                self?.refreshIfOlder(than: Self.refreshEvery)
            }
        }
        nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.screenAsleep = false
                self?.refreshIfOlder(than: Self.refreshEvery)
            }
        }
    }

    func refreshIfOlder(than age: TimeInterval) {
        if let u = updatedAt, Date().timeIntervalSince(u) < age { return }
        refresh()
    }

    /// Rebuilds the menu bar icon and its text, only if the values in it changed.
    private func updateIcon() {
        let items = leftPerTool
        let values = items.flatMap { [$0.five, $0.week] }
        guard values != iconValues else { return }
        iconValues = values
        menuTitle = makeMenuTitle()
        let img = Self.icon(items)
        img.accessibilityDescription = menuTitle
        menuIcon = img
    }

    /// Menu bar text: for each tool, the % left of its tighter limit (5h or weekly), like a health bar.
    private func makeMenuTitle() -> String {
        let parts = tools.map { t -> String in
            guard case .success(let l)? = limits[t] else { return "\(t.short) –" }
            let used = max(l.fiveHour?.current.usedPercent ?? 0, l.weekly?.current.usedPercent ?? 0)
            return "\(t.short) \(Int((100 - min(used, 100)).rounded()))%"
        }
        return parts.joined(separator: " · ")
    }

    /// % left of the 5h and the weekly limit for each tool, nil if unknown.
    var leftPerTool: [(five: Double?, week: Double?)] {
        func left(_ w: LimitWindow?) -> Double? { w.map { 100 - min(max($0.current.usedPercent, 0), 100) } }
        return tools.map { t in
            guard case .success(let l)? = limits[t] else { return (nil, nil) }
            return (left(l.fiveHour), left(l.weekly))
        }
    }

    /// Menu bar icon: two rows of tiny life bars, top row 5h, bottom row week, one column per tool.
    nonisolated static func icon(_ items: [(five: Double?, week: Double?)]) -> NSImage {
        let barW: CGFloat = 3, gap: CGFloat = 1, h: CGFloat = 18, rowH: CGFloat = 7, rowGap: CGFloat = 2
        let size = NSSize(width: CGFloat(items.count) * barW + CGFloat(max(items.count - 1, 0)) * gap, height: h)
        let img = NSImage(size: size, flipped: false) { _ in
            let bottomY = (h - rowH * 2 - rowGap) / 2
            func bar(_ x: CGFloat, _ y: CGFloat, _ left: Double?) {
                let track = NSBezierPath(roundedRect: NSRect(x: x, y: y, width: barW, height: rowH), xRadius: 0.8, yRadius: 0.8)
                guard let left else { NSColor.gray.withAlphaComponent(0.35).setFill(); track.fill(); return }
                (left <= 0 ? NSColor.systemRed.withAlphaComponent(0.5) : NSColor.gray.withAlphaComponent(0.35)).setFill()
                track.fill()
                guard left > 0 else { return }
                let color: NSColor = left >= 50 ? .systemGreen : left >= 20 ? .systemYellow : .systemRed
                color.setFill()
                NSBezierPath(roundedRect: NSRect(x: x, y: y, width: barW, height: max(rowH * left / 100, 1.5)), xRadius: 0.8, yRadius: 0.8).fill()
            }
            for (i, item) in items.enumerated() {
                let x = CGFloat(i) * (barW + gap)
                bar(x, bottomY + rowH + rowGap, item.five)   // top row: 5 hours
                bar(x, bottomY, item.week)                   // bottom row: week
            }
            return true
        }
        img.isTemplate = false
        return img
    }

    private var lastRefresh = Date.distantPast

    /// 100% local refresh: reads only changed local JSONL logs (zero network calls, zero subprocesses).
    func refresh(force: Bool = false) {
        let now = Date()
        let minGap: TimeInterval = force ? 2 : 60
        guard !loading, now.timeIntervalSince(lastRefresh) >= minGap else { return }
        lastRefresh = now
        loading = true
        scanning = true
        let tools = Tool.active
        Task {
            let r = await scanInBackground(tools)
            self.tools = tools
            limits = r.limits
            totals = r.totals
            warnings = r.warnings
            saveCache()
            let done = Date()
            updatedAt = done
            totalsAt = done
            loading = false
            scanning = false
        }
    }

    func refreshTotalsIfOlder(than age: TimeInterval) {
        guard !scanning, Date().timeIntervalSince(totalsAt) >= age else { return }
        refresh()
    }

    private func saveCache() {
        var out: [String: ToolLimits] = [:]
        for (t, r) in limits { if case .success(let l) = r { out[t.rawValue] = l } }
        if let data = try? JSONEncoder().encode(out) { try? data.write(to: Self.cacheURL) }
    }

    private func scanInBackground(_ tools: [Tool]) async -> ScanResult {
        let scanner = self.scanner
        return await withCheckedContinuation { cont in
            scanQueue.async { cont.resume(returning: Self.scanAll(tools, scanner: scanner)) }
        }
    }

    /// One full local scan: token totals per period and limits per tool. Used by the app and by `--dump`.
    nonisolated static func scanAll(_ tools: [Tool], scanner: UsageScanner, now: Date = Date()) -> ScanResult {
        let prices = Prices.load()
        let budgets = LocalBudgets.load()
        let book = PriceBook(prices.table)
        var out = ScanResult()
        out.warnings = [prices.warning, budgets.warning].compactMap { $0 }
        for t in tools {
            let recs = scanner.scan(t)
            out.calls[t] = recs.count
            for p in Period.allCases {
                out.totals[t, default: [:]][p] = UsageScanner.totals(recs, from: p.start, prices: book)
            }
            if t == .codex {
                out.limits[t] = Result { try Limits.codex(files: scanner.files[.codex] ?? []) }
            } else {
                let live = t.isClaude ? Limits.claudeLive(for: t) : nil
                out.limits[t] = .success(Limits.localEstimate(for: t, records: recs, prices: book, budgets: budgets.table, live: live, now: now))
            }
        }
        return out
    }
}

struct ScanResult {
    var limits: [Tool: Result<ToolLimits, Error>] = [:]
    var totals: [Tool: [Period: Totals]] = [:]
    var calls: [Tool: Int] = [:]
    var warnings: [String] = []
}

// MARK: - Formatting

enum Fmt {
    static func tokens(_ n: Int) -> String {
        let d = Double(n)
        switch d {
        case 1e9...: return String(format: "%.2fB", d / 1e9)
        case 1e6...: return String(format: "%.1fM", d / 1e6)
        case 1e3...: return String(format: "%.0fK", d / 1e3)
        default: return "\(n)"
        }
    }
    static func money(_ v: Double) -> String { v >= 1000 ? String(format: "$%.0f", v) : String(format: "$%.2f", v) }
    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .short
        return f
    }()
    private static let resetDayTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "EEE HH:mm"
        return f
    }()
    static func ago(_ d: Date, relativeTo now: Date = Date()) -> String {
        if abs(d.timeIntervalSince(now)) < 60 { return "just now" }
        return relativeFormatter.localizedString(for: d, relativeTo: now)
    }
    static func resets(_ d: Date?, relativeTo now: Date = Date()) -> String {
        guard let d else { return "" }
        let s = d.timeIntervalSince(now)
        if s <= 0 { return "reset" }
        let h = Int(s) / 3600, m = (Int(s) % 3600) / 60
        if h >= 24 {
            return "resets in \(h / 24)d \(h % 24)h (\(resetDayTimeFormatter.string(from: d)))"
        }
        return h > 0 ? "resets in \(h)h \(m)m" : "resets in \(m)m"
    }
}

