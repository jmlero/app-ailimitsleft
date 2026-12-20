import Foundation

/// API price per 1M tokens. Used only to estimate what your usage would cost on the pay-as-you-go API.
struct Price: Codable {
    var input: Double
    var output: Double
    var cacheRead: Double
    var cacheWrite: Double      // 5 minute cache write (Claude) or generic cache write
    var cacheWrite1h: Double?   // 1 hour cache write (Claude)
}

enum Prices {
    /// Keys are model id prefixes. The longest matching prefix wins.
    static let defaults: [String: Price] = [
        // Anthropic (platform.claude.com pricing, Dec 2026)
        "claude-opus-5-5":   Price(input: 4.00, output: 20.00, cacheRead: 0.20, cacheWrite: 5.00, cacheWrite1h: 8.00),
        "claude-sonnet-5-5": Price(input: 2.00, output: 10.00, cacheRead: 0.10, cacheWrite: 2.50, cacheWrite1h: 4.00),
        "claude-haiku-5-5":  Price(input: 0.10, output: 0.50, cacheRead: 0.01, cacheWrite: 0.125, cacheWrite1h: 0.20),
        "claude-fable":      Price(input: 8.00, output: 40.00, cacheRead: 0.20, cacheWrite: 10.00, cacheWrite1h: 16.00),
        "claude-opus":       Price(input: 5.00, output: 25.00, cacheRead: 0.50, cacheWrite: 6.25, cacheWrite1h: 10.00),
        "claude-sonnet":     Price(input: 3.00, output: 15.00, cacheRead: 0.30, cacheWrite: 3.75, cacheWrite1h: 6.00),
        "claude-haiku":      Price(input: 1.00, output: 5.00, cacheRead: 0.10, cacheWrite: 1.25, cacheWrite1h: 2.00),
        // OpenAI (third party price lists, check openai.com/api/pricing)
        "gpt-6.3-astra":     Price(input: 8.00, output: 40.00, cacheRead: 0.40, cacheWrite: 10.00, cacheWrite1h: nil),
        "gpt-6.2-astra":     Price(input: 8.00, output: 40.00, cacheRead: 0.40, cacheWrite: 10.00, cacheWrite1h: nil),
        "gpt-6":             Price(input: 10.00, output: 50.00, cacheRead: 1.00, cacheWrite: 12.50, cacheWrite1h: nil),
        // Google (aistudio.google.com/docs/pricing)
        "gemini-4-carbon":   Price(input: 4.00, output: 20.00, cacheRead: 0.20, cacheWrite: 4.00, cacheWrite1h: nil),
        "gemini-4-neon":     Price(input: 3.00, output: 15.00, cacheRead: 0.15, cacheWrite: 3.00, cacheWrite1h: nil),
        "gemini-4-hydrogen": Price(input: 1.50, output: 7.50, cacheRead: 0.075, cacheWrite: 1.50, cacheWrite1h: nil),
        "gemini-4-helium":   Price(input: 1.50, output: 7.50, cacheRead: 0.075, cacheWrite: 1.50, cacheWrite1h: nil),
        "gemini-helium":     Price(input: 1.50, output: 7.50, cacheRead: 0.075, cacheWrite: 1.50, cacheWrite1h: nil),
    ]

    static var fileURL: URL { AppPaths.support.appendingPathComponent("prices.json") }

    /// Loads prices.json from Application Support, writing the defaults the first time.
    static func load() -> ConfigFile.Loaded<Price> { ConfigFile.load(fileURL, defaults: defaults) }

    static func lookup(_ model: String, in table: [String: Price]) -> Price? {
        let m = model.lowercased()
        var best: (String, Price)?
        for (k, p) in table where m.hasPrefix(k.lowercased()) {
            if best == nil || k.count > best!.0.count { best = (k, p) }
        }
        return best?.1
    }
}

/// Local API-equivalent USD budgets used to estimate 5-hour and 7-day bars offline
/// for tools that do not write quota percentages into local logs (Claude, Antigravity).
struct LocalBudget: Codable {
    var fiveHourUSD: Double
    var weeklyUSD: Double
    /// Optional: one real weekly reset time, as shown by the tool itself (ISO 8601, like "2026-01-08T10:00:00+01:00").
    /// When set, weeks are fixed 7 day slots lined up with it. When not set, a week starts with the first call.
    var weeklyResetAt: Date? = nil
}

enum LocalBudgets {
    static let defaults: [String: LocalBudget] = [
        Tool.claude.rawValue:         LocalBudget(fiveHourUSD: 25, weeklyUSD: 150),
        Tool.claudeSecond.rawValue: LocalBudget(fiveHourUSD: 15, weeklyUSD: 90),
        Tool.antigravity.rawValue:    LocalBudget(fiveHourUSD: 20, weeklyUSD: 120),
    ]

    static var fileURL: URL { AppPaths.support.appendingPathComponent("budgets.json") }

    static func defaultFor(_ tool: Tool) -> LocalBudget {
        defaults[tool.rawValue] ?? LocalBudget(fiveHourUSD: 20, weeklyUSD: 120)
    }

    static func load() -> ConfigFile.Loaded<LocalBudget> { ConfigFile.load(fileURL, defaults: defaults) }
}

/// A price table that remembers the price found for each model, so the prefix search runs once per model.
/// Not thread safe: use one per scan.
final class PriceBook {
    let table: [String: Price]
    private var memo: [String: Price?] = [:]
    init(_ table: [String: Price]) { self.table = table }

    func price(_ model: String) -> Price? {
        if let p = memo[model] { return p }
        let p = Prices.lookup(model, in: table)
        memo[model] = p
        return p
    }

    /// USD for one call, nil if the model has no price.
    func cost(_ r: UsageRecord) -> Double? {
        guard let p = price(r.model) else { return nil }
        let c = Double(r.input) * p.input + Double(r.output) * p.output + Double(r.cacheRead) * p.cacheRead
            + Double(r.cacheWrite) * p.cacheWrite + Double(r.cacheWrite1h) * (p.cacheWrite1h ?? p.cacheWrite)
        return c / 1_000_000
    }
}

/// The user-editable JSON tables (prices.json, budgets.json).
enum ConfigFile {
    struct Loaded<V> {
        var table: [String: V]
        var warning: String?    // set when the file exists but cannot be read
    }

    /// Writes the defaults only when the file does not exist yet, so a typo never wipes the user's edits.
    /// If the file cannot be read, the defaults are used for now and a warning is returned.
    static func load<V: Codable>(_ url: URL, defaults: [String: V]) -> Loaded<V> {
        guard FileManager.default.fileExists(atPath: url.path) else {
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            enc.dateEncodingStrategy = .iso8601
            if let data = try? enc.encode(defaults) { try? data.write(to: url) }
            return Loaded(table: defaults)
        }
        do {
            let dec = JSONDecoder()
            dec.dateDecodingStrategy = .iso8601
            let table = try dec.decode([String: V].self, from: Data(contentsOf: url))
            return Loaded(table: defaults.merging(table) { _, user in user })   // new entries in the code still show up
        } catch {
            return Loaded(table: defaults, warning: "\(url.lastPathComponent) has an error, using the defaults. Fix the file to use your values.")
        }
    }
}

enum AppPaths {
    static let home = FileManager.default.homeDirectoryForCurrentUser
    /// The app's own folder, created once on first use.
    static let support: URL = {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ailimitsleft")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()
}
