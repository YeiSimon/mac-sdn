import SwiftUI
import NetswKit

/// Live throughput, per-outlet split and the busiest connections, from sing-box's local API.
struct TrafficCard: View {
    @Environment(Store.self) private var store

    var body: some View {
        let t = store.traffic
        Card(padding: 0) {
            VStack(alignment: .leading, spacing: 0) {
                SectionHeader(title: "Traffic", subtitle: subtitle(t)).padding(20)
                Divider().overlay(Theme.border)
                if t.latest == nil {
                    Text(store.mode == .off || store.mode == nil ? "netsw is off: no traffic goes through mac-sdn."
                                                                 : (store.trafficError ?? "Waiting for sing-box…"))
                        .font(.system(size: 13)).foregroundStyle(Theme.secondary)
                        .frame(maxWidth: .infinity).padding(28)
                } else {
                    HStack(alignment: .top, spacing: 0) {
                        throughput(t).frame(width: 280, alignment: .leading).padding(20)
                        Divider().overlay(Theme.border)
                        outlets(t).frame(width: 250, alignment: .leading).padding(20)
                        Divider().overlay(Theme.border)
                        topFlows(t).frame(maxWidth: .infinity, alignment: .leading).padding(20)
                    }
                }
            }
        }
    }

    private func subtitle(_ t: TrafficMeter) -> String {
        guard let s = t.latest else { return "Live from sing-box's local API" }
        return "Live from sing-box · \(s.connections.count) connections · since start ↓\(ByteFormat.bytes(Double(s.downloadTotal))) ↑\(ByteFormat.bytes(Double(s.uploadTotal)))"
    }

    private func throughput(_ t: TrafficMeter) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 22) {
                metric("Download", ByteFormat.rate(t.rate.down), Theme.text)
                metric("Upload", ByteFormat.rate(t.rate.up), Theme.secondary)
            }
            Sparkline(samples: t.history).frame(height: 64)
            Text("Last \(max(1, t.history.count / 60)) min, sampled every second").font(.system(size: 11)).foregroundStyle(Theme.tertiary)
        }
    }

    private func metric(_ title: String, _ value: String, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) { RoundedRectangle(cornerRadius: 1).fill(color).frame(width: 10, height: 2); Eyebrow(text: title) }
            Text(value).font(Theme.metric).foregroundStyle(Theme.text).monospacedDigit()
        }
    }

    private func outlets(_ t: TrafficMeter) -> some View {
        let peak = max(1, t.byOutlet.map(\.rate.total).max() ?? 1)
        return VStack(alignment: .leading, spacing: 12) {
            Eyebrow(text: "By outlet")
            ForEach(t.byOutlet) { g in
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Pill(text: g.id)
                        Spacer()
                        Text("↓\(ByteFormat.rate(g.rate.down))  ↑\(ByteFormat.rate(g.rate.up))").font(Theme.monoSmall).foregroundStyle(Theme.text)
                    }
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Theme.raised)
                            Capsule().fill(g.id == "direct" ? Theme.green : Theme.amber)
                                .frame(width: max(2, geo.size.width * g.rate.total / peak))
                        }
                    }.frame(height: 4)
                    Text("\(g.connections) connections · \(ByteFormat.bytes(Double(g.bytes))) open").font(.system(size: 11)).foregroundStyle(Theme.tertiary)
                }
            }
            if t.byOutlet.isEmpty { Text("No open connections").font(.system(size: 12)).foregroundStyle(Theme.tertiary) }
        }
    }

    private func topFlows(_ t: TrafficMeter) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Eyebrow(text: "Busiest connections")
            ForEach(t.flows.prefix(8)) { f in
                HStack(spacing: 8) {
                    Text(f.connection.label).font(Theme.monoSmall).foregroundStyle(Theme.text).lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .help("\(f.connection.label) → \(f.connection.metadata.destinationIP):\(f.connection.metadata.destinationPort) (\(f.connection.metadata.network))")
                        .textSelection(.enabled)
                    if let d = f.connection.destination {
                        Text(d).font(Theme.monoSmall).foregroundStyle(Theme.secondary).lineLimit(1).frame(width: 84, alignment: .leading)
                    } else {
                        Text("—").font(Theme.monoSmall).foregroundStyle(Theme.tertiary).frame(width: 84, alignment: .leading)
                    }
                    Pill(text: f.connection.outlet, color: f.connection.outlet == "direct" ? nil : Theme.amber)
                    Text("↓\(ByteFormat.rate(f.rate.down))").font(Theme.monoSmall).foregroundStyle(Theme.text)
                        .monospacedDigit().frame(width: 84, alignment: .trailing)
                }
            }
            if t.flows.isEmpty { Text("No open connections").font(.system(size: 12)).foregroundStyle(Theme.tertiary) }
        }
    }
}

/// Download (solid) and upload (muted) rates over time, scaled to the window's peak.
struct Sparkline: View {
    let samples: [TrafficMeter.Sample]

    var body: some View {
        Canvas { ctx, size in
            guard samples.count > 1 else { return }
            let peak = max(1, samples.map { max($0.rate.down, $0.rate.up) }.max() ?? 1)
            func path(_ value: (Rate) -> Double) -> Path {
                var p = Path()
                for (i, s) in samples.enumerated() {
                    let pt = CGPoint(x: size.width * CGFloat(i) / CGFloat(samples.count - 1),
                                     y: size.height - size.height * CGFloat(value(s.rate) / peak))
                    if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
                }
                return p
            }
            ctx.stroke(path { $0.up }, with: .color(Theme.secondary), lineWidth: 1)
            ctx.stroke(path { $0.down }, with: .color(Theme.text), lineWidth: 1.5)
        }
        .background(alignment: .bottom) { Rectangle().fill(Theme.border).frame(height: 1) }
    }
}
