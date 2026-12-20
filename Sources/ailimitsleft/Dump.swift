import SwiftUI
import AppKit
import Foundation

/// `ailimitsleft --dump` prints everything to the terminal and exits. Handy for checking numbers.
enum Dump {
    static func runIfRequested() {
        if let i = CommandLine.arguments.firstIndex(of: "--panel"), i + 1 < CommandLine.arguments.count {
            // Renders the panel with real data to a PNG file, for checking the design.
            let out = URL(fileURLWithPath: CommandLine.arguments[i + 1])
            _ = NSApplication.shared
            NSApplication.shared.setActivationPolicy(.prohibited)
            Task { @MainActor in
                let store = Store()
                FileHandle.standardError.write("store created\n".data(using: .utf8)!)
                while store.updatedAt == nil || store.scanning { try? await Task.sleep(nanoseconds: 200_000_000) }
                FileHandle.standardError.write("data loaded\n".data(using: .utf8)!)
                // Same view type the real menu bar panel uses, so sizing and scrolling are checked too.
                let host = NSHostingView(rootView: PanelView().environmentObject(store))
                host.frame = NSRect(origin: .zero, size: host.fittingSize)
                host.layoutSubtreeIfNeeded()
                // The panel measures its own content height after the first layout: let it settle, then size again.
                try? await Task.sleep(nanoseconds: 300_000_000)
                host.frame = NSRect(origin: .zero, size: host.fittingSize)
                host.layoutSubtreeIfNeeded()
                FileHandle.standardError.write("panel size \(host.fittingSize)\n".data(using: .utf8)!)
                if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                    host.cacheDisplay(in: host.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: out)
                }
                exit(0)
            }
            NSApplication.shared.run()
        }
        if let i = CommandLine.arguments.firstIndex(of: "--icon"), i + 1 < CommandLine.arguments.count {
            // Writes a sample menu bar icon (at 8x) to a PNG file, for checking the drawing.
            let img = Store.icon([(88, 98), (100, 100), (0, 84), (71, 12)])
            let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(img.size.width * 8), pixelsHigh: Int(img.size.height * 8),
                                       bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            rep.size = img.size
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            NSColor(white: 0.15, alpha: 1).setFill(); NSRect(origin: .zero, size: img.size).fill()
            img.draw(in: NSRect(origin: .zero, size: img.size))
            NSGraphicsContext.restoreGraphicsState()
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: CommandLine.arguments[i + 1]))
            exit(0)
        }
        guard CommandLine.arguments.contains("--dump") else { return }
        let start = Date()
        let r = Store.scanAll(Tool.active, scanner: UsageScanner())
        for w in r.warnings { print("! \(w)") }
        for t in Tool.active {
            switch r.limits[t] {
            case .success(let l)?:
                func w(_ x: LimitWindow?) -> String {
                    guard let x = x?.current else { return "n/a" }
                    return String(format: "%.1f%% used, %@", x.usedPercent, Fmt.resets(x.resetsAt))
                }
                print("\(t.rawValue) [\(l.plan ?? "?")]  5h: \(w(l.fiveHour))  week: \(w(l.weekly))")
                if let e = l.extra { print("   \(e)") }
                if let n = l.note { print("   ! \(n)") }
                if let a = l.asOf { print("   \(a), \(Fmt.ago(l.fetchedAt))") }
            case .failure(let e)?:
                print("\(t.rawValue): \(e.localizedDescription)")
            case nil:
                print("\(t.rawValue): no local logs found")
            }
            let cols = Period.allCases.map { p -> String in
                let x = r.totals[t]?[p] ?? Totals()
                return "\(p.rawValue): \(Fmt.tokens(x.tokens)) \(Fmt.money(x.cost))" + (x.unpricedTokens > 0 ? " (unpriced \(Fmt.tokens(x.unpricedTokens)))" : "")
            }
            print("   \(r.calls[t] ?? 0) calls  " + cols.joined(separator: " | "))
        }
        print(String(format: "scan took %.1fs", Date().timeIntervalSince(start)))
        exit(0)
    }
}
