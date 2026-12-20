import SwiftUI
import ServiceManagement

// MARK: - Theme: dark game HUD, but plain readable text

enum HUD {
    static let bgTop = Color(red: 0.08, green: 0.09, blue: 0.17)
    static let bgBottom = Color(red: 0.11, green: 0.10, blue: 0.22)
    static let card = Color.white.opacity(0.05)
    static let gold = Color(red: 1.0, green: 0.84, blue: 0.30)
    static let text = Color.white
    static let dim = Color.white.opacity(0.62)
    static let faint = Color.white.opacity(0.55)
    static let warn = Color(red: 1.0, green: 0.78, blue: 0.25)
    static let ko = Color(red: 1.0, green: 0.32, blue: 0.32)

    static func ui(_ size: CGFloat, _ w: Font.Weight = .regular) -> Font { .system(size: size, weight: w) }
    static func round(_ size: CGFloat, _ w: Font.Weight = .bold) -> Font { .system(size: size, weight: w, design: .rounded) }
    static func num(_ size: CGFloat, _ w: Font.Weight = .semibold) -> Font { .system(size: size, weight: w, design: .rounded).monospacedDigit() }
}

extension Tool {
    var color: Color {
        switch self {
        case .claude: Color(red: 0.95, green: 0.55, blue: 0.38)
        case .claudeSecond: Color(red: 1.0, green: 0.56, blue: 0.72)
        case .codex: Color(red: 0.35, green: 0.78, blue: 0.98)
        case .antigravity: Color(red: 0.72, green: 0.58, blue: 1.0)
        }
    }
    var player: String {
        switch self { case .claude: "P1"; case .claudeSecond: "P2"; case .codex: "P3"; case .antigravity: "P4" }
    }
}

extension Fmt {
    private static let weekdayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "EEE"
        return f
    }()

    /// Short reset text: "3h 55m", "12m" or "Fri · 5d 22h".
    static func resetShort(_ d: Date?, relativeTo now: Date = Date()) -> String {
        guard let d else { return "" }
        let s = d.timeIntervalSince(now)
        if s <= 0 { return "now" }
        let h = Int(s) / 3600, m = (Int(s) % 3600) / 60
        if h >= 24 {
            return "\(weekdayFormatter.string(from: d)) · \(h / 24)d \(h % 24)h"
        }
        return h > 0 ? "\(h)h \(m)m" : "\(m)m"
    }
}

// MARK: - Panel

struct PanelView: View {
    @EnvironmentObject var store: Store
    @State private var loginStatus = SMAppService.mainApp.status
    @State private var loginError: String?
    @State private var panelVisible = false
    /// Height of the content, measured. Remembered between openings so the panel opens at the right size.
    @State private var contentHeight = PanelView.lastHeight
    private static var lastHeight: CGFloat = 700

    var body: some View {
        let maxHeight = (NSScreen.main?.visibleFrame.height ?? 800) - 30
        // Single minute ticker, paused completely while the popover is hidden to save battery.
        TimelineView(.animation(minimumInterval: 60, paused: !panelVisible)) { ctx in
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 10) {
                    header(now: ctx.date)
                    ForEach(store.tools) { t in PlayerCard(tool: t, result: store.limits[t], now: ctx.date) }
                    CostTable()
                    ForEach(store.warnings, id: \.self) { w in
                        Label(w, systemImage: "exclamationmark.triangle.fill")
                            .font(HUD.ui(11.5, .medium)).foregroundStyle(HUD.warn)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    footer
                }
                .padding(14)
                .background(GeometryReader { g in
                    Color.clear
                        .onAppear { setHeight(g.size.height) }
                        .onChange(of: g.size.height) { _, h in setHeight(h) }
                })
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        // A ScrollView has almost no height of its own, and the menu bar window takes the height of its
        // content, so give it the measured content height (capped by the screen). Without this the panel
        // opens as a 10 point high strip.
        .frame(width: 390, height: min(contentHeight, maxHeight))
        .background(LinearGradient(colors: [HUD.bgTop, HUD.bgBottom], startPoint: .top, endPoint: .bottom))
        .environment(\.colorScheme, .dark)
        // Rescan the token logs when the panel opens, at most every 10 minutes (cheap: it only reads changed files).
        .onAppear {
            panelVisible = true
            store.refreshTotalsIfOlder(than: Store.refreshEvery)
        }
        .onDisappear { panelVisible = false }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            panelVisible = true
            loginStatus = SMAppService.mainApp.status
            store.refreshTotalsIfOlder(than: Store.refreshEvery)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            panelVisible = false
        }
    }

    private func setHeight(_ h: CGFloat) {
        guard h > 0, h != contentHeight else { return }
        contentHeight = h
        Self.lastHeight = h
    }

    func header(now: Date) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "gamecontroller.fill").font(.system(size: 15)).foregroundStyle(HUD.gold)
            Text("ailimitsleft").font(HUD.round(18, .heavy)).foregroundStyle(HUD.text)
            Spacer()
            if store.loading || store.scanning {
                ProgressView().controlSize(.small)
            } else if let u = store.updatedAt {
                Text("Updated \(Fmt.ago(u, relativeTo: now))").font(HUD.ui(12)).foregroundStyle(HUD.dim)
            }
            Button { store.refresh(force: true) } label: {
                Image(systemName: "arrow.clockwise").font(.system(size: 13, weight: .semibold))
            }
            .buttonStyle(.borderless).foregroundStyle(HUD.text)
            .help("Rescan local logs now").accessibilityLabel("Refresh now")
        }
        .padding(.horizontal, 2)
    }

    var footer: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let e = loginError {
                Label("Open at login: \(e)", systemImage: "exclamationmark.triangle.fill")
                    .font(HUD.ui(11.5, .medium)).foregroundStyle(HUD.warn)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 14) {
                Toggle(isOn: Binding(
                    get: { loginStatus == .enabled || loginStatus == .requiresApproval },
                    set: { on in
                        let app = SMAppService.mainApp
                        do {
                            if on { try app.register() } else { try app.unregister() }
                            loginError = nil
                        } catch {
                            loginError = error.localizedDescription
                        }
                        loginStatus = app.status
                        if loginStatus == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
                    })) { Text("Open at login").font(HUD.ui(12)) }
                    .toggleStyle(.checkbox)
                Spacer()
                Button("Budgets") { _ = LocalBudgets.load(); NSWorkspace.shared.open(LocalBudgets.fileURL) }
                Button("Prices") { _ = Prices.load(); NSWorkspace.shared.open(Prices.fileURL) }
                Button("Quit") { NSApp.terminate(nil) }
            }
            .buttonStyle(.borderless)
            .font(HUD.ui(12, .medium))
            .foregroundStyle(HUD.dim)
        }
        .padding(.horizontal, 2)
    }
}

// MARK: - Player card

struct PlayerCard: View {
    let tool: Tool
    let result: Result<ToolLimits, Error>?
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Text(tool.player).font(HUD.round(10, .heavy)).foregroundStyle(.black.opacity(0.85))
                    .padding(.horizontal, 4).padding(.vertical, 1.5)
                    .background(tool.color, in: RoundedRectangle(cornerRadius: 3))
                Text(tool.rawValue).font(HUD.round(15, .bold)).foregroundStyle(HUD.text)
                if case .success(let l)? = result, let plan = l.plan {
                    Text(plan).font(HUD.ui(11, .medium)).foregroundStyle(tool.color)
                }
                Spacer()
                if isKO {
                    Text("K.O.").font(HUD.round(14, .black)).foregroundStyle(HUD.ko)
                        .shadow(color: HUD.ko.opacity(0.7), radius: 3)
                }
            }
            content
        }
        .padding(.vertical, 10).padding(.leading, 13).padding(.trailing, 11)
        .background(alignment: .leading) {
            ZStack(alignment: .leading) {
                HUD.card
                tool.color.frame(width: 3)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    var isKO: Bool {
        guard case .success(let l)? = result else { return false }
        return [l.fiveHour, l.weekly].contains { ($0?.current.usedPercent ?? 0) >= 100 }
    }

    @ViewBuilder var content: some View {
        switch result {
        case nil:
            Text("Loading…").font(HUD.ui(12)).foregroundStyle(HUD.dim)
        case .failure(let e)?:
            Label(e.localizedDescription, systemImage: "exclamationmark.triangle.fill")
                .font(HUD.ui(12, .medium)).foregroundStyle(HUD.warn)
        case .success(let l)?:
            VStack(alignment: .leading, spacing: 7) {
                LifeRow(title: "5 hours", window: l.fiveHour?.current, now: now)
                LifeRow(title: "Week", window: l.weekly?.current, now: now)
            }
            if let x = l.extra {
                Text(x).font(HUD.ui(11.5)).foregroundStyle(HUD.dim)
            }
            // Real limits written by the tool itself can be old (last Codex session, last Claude Code message).
            if let asOf = l.asOf, now.timeIntervalSince(l.fetchedAt) > 15 * 60 {
                Text("\(asOf), \(Fmt.ago(l.fetchedAt, relativeTo: now))")
                    .font(HUD.ui(11.5)).foregroundStyle(HUD.faint)
            }
            if let n = l.note {
                Label(n, systemImage: "exclamationmark.triangle.fill")
                    .font(HUD.ui(11.5, .medium)).foregroundStyle(HUD.warn)
            }
        }
    }
}

struct LifeRow: View {
    let title: String
    let window: LimitWindow?
    let now: Date

    var body: some View {
        HStack(spacing: 10) {
            Text(title).font(HUD.ui(12.5)).foregroundStyle(HUD.dim).frame(width: 52, alignment: .leading)
            if let w = window {
                let left = 100 - min(max(w.usedPercent, 0), 100)
                HealthBar(left: left)
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text("\(Int(left.rounded()))%").font(HUD.num(15, .bold)).foregroundStyle(HealthBar.colors(left)[0])
                    Text("left").font(HUD.ui(11)).foregroundStyle(HUD.faint)
                }
                .frame(width: 70, alignment: .leading)
                HStack(spacing: 3) {
                    Image(systemName: "arrow.clockwise").font(.system(size: 9, weight: .semibold)).foregroundStyle(HUD.faint)
                    Text(Fmt.resetShort(w.resetsAt, relativeTo: now)).font(HUD.num(12, .regular)).foregroundStyle(HUD.dim)
                }
                .frame(width: 92, alignment: .trailing)
                    .help("Refills on \(w.resetsAt.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "?")")
            } else {
                Text("not reported").font(HUD.ui(12)).foregroundStyle(HUD.faint)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// Fighting game style life bar: full when you have quota, drains as you use it.
struct HealthBar: View {
    let left: Double    // 0...100

    var body: some View {
        GeometryReader { geo in
            let c = Self.colors(left)
            ZStack(alignment: .leading) {
                Capsule().fill(Color.black.opacity(0.5))
                Capsule()
                    .fill(LinearGradient(colors: c, startPoint: .top, endPoint: .bottom))
                    .frame(width: left > 0 ? max(geo.size.width * left / 100, geo.size.height) : 0)
                    .shadow(color: c[0].opacity(left < 20 ? 0.8 : 0), radius: 4)
                Capsule().strokeBorder(.white.opacity(0.22), lineWidth: 1)
            }
            .animation(.easeOut(duration: 0.6), value: left)
        }
        .frame(height: 10)
    }

    static func colors(_ left: Double) -> [Color] {
        switch left {
        case 50...: [Color(red: 0.45, green: 0.92, blue: 0.40), Color(red: 0.16, green: 0.68, blue: 0.24)]
        case 20..<50: [Color(red: 1.0, green: 0.86, blue: 0.30), Color(red: 0.92, green: 0.62, blue: 0.05)]
        default: [Color(red: 1.0, green: 0.42, blue: 0.38), Color(red: 0.80, green: 0.12, blue: 0.10)]
        }
    }
}

// MARK: - Cost table

struct CostTable: View {
    @EnvironmentObject var store: Store

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: "dollarsign.circle.fill").font(.system(size: 14)).foregroundStyle(HUD.gold)
                Text("API cost").font(HUD.round(15, .bold)).foregroundStyle(HUD.text)
                Text("tokens below each price").font(HUD.ui(11)).foregroundStyle(HUD.faint)
            }
            Grid(alignment: .trailing, horizontalSpacing: 18, verticalSpacing: 8) {
                GridRow {
                    Text("").gridColumnAlignment(.leading)
                    ForEach(Period.allCases) { Text($0.rawValue).font(HUD.ui(11.5, .medium)).foregroundStyle(HUD.dim) }
                }
                ForEach(store.tools) { t in
                    let empty = (store.totals[t]?[.month]?.tokens ?? 1) == 0
                    GridRow {
                        HStack(spacing: 6) {
                            Circle().fill(t.color).frame(width: 7, height: 7)
                            Text(t.rawValue).font(HUD.ui(12.5)).foregroundStyle(HUD.text)
                        }
                        ForEach(Period.allCases) { p in cell(store.totals[t]?[p]) }
                    }
                    .opacity(empty ? 0.45 : 1)
                }
                Rectangle().fill(.white.opacity(0.12)).frame(height: 1).gridCellColumns(4)
                GridRow {
                    Text("Total").font(HUD.round(13, .heavy)).foregroundStyle(HUD.gold)
                    ForEach(Period.allCases) { p in
                        cell(store.tools.compactMap { store.totals[$0]?[p] }.reduce(Totals(), +), total: true)
                    }
                }
            }
            Text("What this usage would cost on the pay-as-you-go API, not what you pay for your plans.")
                .font(HUD.ui(11)).foregroundStyle(HUD.faint).fixedSize(horizontal: false, vertical: true)
            let month = store.tools.compactMap { store.totals[$0]?[.month] }.reduce(Totals(), +)
            if month.unpricedTokens > 0 {
                Text("\(Fmt.tokens(month.unpricedTokens)) tokens from models with no price set.")
                    .font(HUD.ui(11)).foregroundStyle(HUD.warn)
            }
        }
        .padding(12)
        .background(HUD.card, in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder func cell(_ t: Totals?, total: Bool = false) -> some View {
        if let t {
            VStack(alignment: .trailing, spacing: 1) {
                Text(Fmt.money(t.cost)).font(HUD.num(13, total ? .heavy : .semibold))
                    .foregroundStyle(total ? HUD.gold : HUD.text)
                Text(Fmt.tokens(t.tokens)).font(HUD.num(10.5, .regular)).foregroundStyle(HUD.faint)
            }
        } else {
            Text("…").font(HUD.ui(12)).foregroundStyle(HUD.faint)
        }
    }
}
