import AppKit
import NetswKit
import SwiftUI

/// `MacSDN --snapshot <dir>` renders the main window and the menu-bar panel with demo data into PNGs
/// (dark and light) for the README. Deterministic, no network, no netsw calls, no screen-recording permission.
enum Snapshot {
    @MainActor static func render(to dir: URL) {
        _ = NSApplication.shared
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = Demo.store()
        for (name, appearance, scheme) in [("dark", NSAppearance.Name.darkAqua, ColorScheme.dark),
                                           ("light", .aqua, .light)] {
            NSApp.appearance = NSAppearance(named: appearance)
            write(MainView().environment(store).environment(\.isSnapshot, true)
                .environment(\.colorScheme, scheme).frame(width: 1180),
                  to: dir.appendingPathComponent("main-\(name).png"), scheme: scheme)
            write(MenuBarView().environment(store).environment(\.colorScheme, scheme)
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.border, lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 10)),
                  to: dir.appendingPathComponent("menubar-\(name).png"), scheme: scheme)
            let doc = Demo.rules()
            let wildcard = doc.destinations.first { $0.isWildcard }!
            write(RulesSheet(startAdding: false,
                             editing: .init(draft: DestinationDraft(wildcard), original: wildcard),
                             intranetText: doc.intranet.joined(separator: ", "), loaded: true)
                .environment(store).environment(\.isSnapshot, true).environment(\.colorScheme, scheme),
                  to: dir.appendingPathComponent("rules-\(name).png"), scheme: scheme)
        }
        print("wrote screenshots to \(dir.path)")
    }

    /// 1024×1024 app icon: black rounded square on the macOS icon grid, a route that forks in two, one green node.
    @MainActor static func renderIcon(to url: URL) {
        _ = NSApplication.shared
        let renderer = ImageRenderer(content: AppIconView())
        renderer.scale = 1
        guard let image = renderer.cgImage else { print("icon render failed"); exit(1) }
        try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: url)
    }

    @MainActor private static func write<V: View>(_ view: V, to url: URL, scheme: ColorScheme) {
        let renderer = ImageRenderer(content: view.background(Theme.background))
        renderer.scale = 2
        guard let image = renderer.cgImage else { print("render failed: \(url.lastPathComponent)"); return }
        let rep = NSBitmapImageRep(cgImage: image)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }
}

/// Demo data shaped like real `netsw status` / `netsw log` output (see Tests/NetswKitTests/Fixtures).
enum Demo {
    static func rules() -> RulesDocument {
        func d(_ id: String, _ host: String, _ port: Int = 443, probe: String? = nil) -> RulesDocument.Destination {
            .init(id: id, host: host, port: port, outlets: ["direct", "iphone"], probeSet: probe != nil, probe: probe)
        }
        return RulesDocument(file: "rules.local.yaml", editable: true, intranetReviewed: true,
                             intranet: ["corp.example.com", "intranet.example"],
                             destinations: [d("github", "github.com"), d("tokens", "token.example.net"),
                                            d("games", "api.example.org"), d("trace", "www.cloudflare.com"),
                                            d("example", "example.com"),
                                            d("example-www", "www.*.example.com", probe: "www.demo.example.com")],
                             error: nil, dualProblem: nil)
    }

    static func traffic() -> TrafficMeter {
        var m = TrafficMeter()
        let start = ISO8601DateFormatter().date(from: "2026-12-16T10:25:00+08:00")!
        let flows: [(String, String, [String], Double)] = [
            ("c1", "github.com", ["iphone", "dest-github"], 1_900_000), ("c2", "objects.githubusercontent.com", ["direct"], 1_200_000),
            ("c3", "token.example.net", ["direct", "dest-tokens"], 240_000), ("c4", "www.demo.example.com", ["iphone", "dest-example-www"], 180_000),
            ("c5", "api.example.org", ["direct", "dest-games"], 42_000), ("c6", "fonts.gstatic.com", ["direct"], 9_000),
            ("c7", "www.cloudflare.com", ["direct", "dest-trace"], 1_200), ("c8", "updates.example.org", ["direct"], 0),
        ]
        var down: [String: Int64] = [:], up: [String: Int64] = [:]
        var totalDown: Int64 = 1_840_000_000, totalUp: Int64 = 96_000_000
        for i in 0...300 {
            let wave = 0.55 + 0.45 * sin(Double(i) / 9) * cos(Double(i) / 23)
            let conns = flows.map { id, host, chains, r -> TrafficSnapshot.Connection in
                down[id, default: 50_000] += Int64(r * wave)
                up[id, default: 5_000] += Int64(r * wave / 14)
                return .init(id: id, metadata: .init(host: host, destinationIP: "203.0.113.7", destinationPort: "443", network: "tcp", type: "tun/tun"),
                             upload: up[id]!, download: down[id]!, start: "2026-12-16T10:20:00+08:00", chains: chains, rule: "final")
            }
            totalDown += Int64(3_600_000 * wave); totalUp += Int64(260_000 * wave)
            m.record(TrafficSnapshot(downloadTotal: totalDown, uploadTotal: totalUp, connections: conns), at: start.addingTimeInterval(Double(i)))
        }
        return m
    }

    @MainActor static func store() -> Store {
        let store = Store(demo: true)
        store.loadDemoRules(rules())
        store.loadDemoTraffic(traffic())
        let now = ISO8601DateFormatter().date(from: "2026-12-16T10:30:00+08:00")!
        let status = try! StatusParser.parse("""
        running (tun)
        {"github": {"outlet": "iphone", "healthy": ["direct", "iphone"], "pin": "iphone"}, "tokens": {"outlet": "direct", "healthy": ["direct", "iphone"], "pin": null}, "games": {"outlet": "direct", "healthy": ["direct", "iphone"], "pin": null}, "trace": {"outlet": "direct", "healthy": ["direct", "iphone"], "pin": null}, "example": {"outlet": "direct", "healthy": [], "pin": null}, "example-www": {"outlet": "iphone", "healthy": ["iphone"], "pin": null}}
        saved pins {'github': 'iphone'}
        """)
        let log = """
        2026-12-16T09:31:02+08:00 TUN check direct HTTPS 200 (0.05s)
        2026-12-16T09:31:02+08:00 TUN check iphone HTTPS 200 (0.21s)
        2026-12-16T09:31:03+08:00 TUN check direct HTTPS 200 (0.04s)
        2026-12-16T09:31:03+08:00 TUN verified: direct -> iphone -> direct
        2026-12-16T09:31:03+08:00 started (tun)
        2026-12-16T09:42:33+08:00 example direct -> iphone (health)
        2026-12-16T09:42:33+08:00 example-www direct -> iphone (health)
        2026-12-16T09:51:04+08:00 tokens direct -> iphone (health)
        2026-12-16T09:58:34+08:00 tokens iphone -> direct (health)
        2026-12-16T10:05:12+08:00 github direct -> iphone (pinned)
        2026-12-16T10:12:43+08:00 example iphone -> direct (all failed)
        2026-12-16T10:24:13+08:00 example-www iphone -> direct (all failed)
        2026-12-16T10:24:43+08:00 example-www direct -> iphone (health)
        """
        let events = LogParser.parse(log)
        var history = HealthHistory()
        history.record(status, at: now.addingTimeInterval(-60))
        store.loadDemo(status: status, events: events, history: history, now: now)
        return store
    }
}

struct AppIconView: View {
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 185, style: .continuous)
                .fill(LinearGradient(colors: [Color(white: 0.11), Color(white: 0.02)], startPoint: .top, endPoint: .bottom))
                .overlay(RoundedRectangle(cornerRadius: 185, style: .continuous)
                    .strokeBorder(Color(white: 0.25), lineWidth: 4))
                .frame(width: 824, height: 824)
            Canvas { ctx, _ in
                let white = GraphicsContext.Shading.color(.white)
                let dim = GraphicsContext.Shading.color(Color(white: 0.45))
                var trunk = Path()
                trunk.move(to: CGPoint(x: 300, y: 512)); trunk.addLine(to: CGPoint(x: 470, y: 512))
                var upper = Path()
                upper.move(to: CGPoint(x: 470, y: 512))
                upper.addCurve(to: CGPoint(x: 724, y: 392), control1: CGPoint(x: 580, y: 512), control2: CGPoint(x: 600, y: 392))
                var lower = Path()
                lower.move(to: CGPoint(x: 470, y: 512))
                lower.addCurve(to: CGPoint(x: 724, y: 632), control1: CGPoint(x: 580, y: 512), control2: CGPoint(x: 600, y: 632))
                let stroke = StrokeStyle(lineWidth: 34, lineCap: .round)
                ctx.stroke(lower, with: dim, style: stroke)
                ctx.stroke(trunk, with: white, style: stroke)
                ctx.stroke(upper, with: white, style: stroke)
                ctx.fill(Path(ellipseIn: CGRect(x: 262, y: 474, width: 76, height: 76)), with: white)
                ctx.fill(Path(ellipseIn: CGRect(x: 686, y: 594, width: 76, height: 76)), with: dim)
                ctx.fill(Path(ellipseIn: CGRect(x: 672, y: 340, width: 104, height: 104)), with: .color(Theme.green))
            }
            .frame(width: 1024, height: 1024)
        }
        .frame(width: 1024, height: 1024)
    }
}
