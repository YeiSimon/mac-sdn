import NetswKit
import SwiftUI

/// Content of the menu-bar window: overall state, per-destination outlet, quick actions.
struct MenuBarView: View {
    @Environment(Store.self) private var store
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        let mode = store.mode
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Dot(color: Theme.color(store.overall), size: 10, glow: true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("mac-sdn · \(store.overall.title)").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text)
                    Text(mode?.label ?? store.statusError ?? "Loading").font(.system(size: 11)).foregroundStyle(Theme.secondary).lineLimit(1)
                }
                Spacer()
                if let u = store.lastUpdated { Text(relative(u, now: store.clock)).font(.system(size: 10)).foregroundStyle(Theme.tertiary) }
            }
            .padding(14)
            if store.traffic.latest != nil {
                Divider().overlay(Theme.border)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 14) {
                        Text("↓ \(ByteFormat.rate(store.traffic.rate.down))").font(.system(size: 13, weight: .semibold, design: .monospaced))
                            .foregroundStyle(Theme.text)
                        Text("↑ \(ByteFormat.rate(store.traffic.rate.up))").font(.system(size: 13, design: .monospaced))
                            .foregroundStyle(Theme.secondary)
                        Spacer()
                        Text(store.traffic.byOutlet.map { "\($0.id) \($0.connections)" }.joined(separator: " · "))
                            .font(Theme.monoSmall).foregroundStyle(Theme.tertiary)
                    }
                    Sparkline(samples: Array(store.traffic.history.suffix(120))).frame(height: 28)
                }.padding(.horizontal, 14).padding(.vertical, 10)
            }
            Divider().overlay(Theme.border)
            VStack(spacing: 0) {
                if store.destinations.isEmpty {
                    Text(mode == .off ? "netsw is off" : "No live status").font(.system(size: 12)).foregroundStyle(Theme.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 6)
                }
                ForEach(store.destinations) { d in
                    HStack(spacing: 8) {
                        Dot(color: Theme.color(d.condition), size: 6)
                        Text(d.name).font(.system(size: 12)).foregroundStyle(Theme.text)
                        Spacer()
                        if d.pin != nil { Image(systemName: "pin.fill").font(.system(size: 9)).foregroundStyle(Theme.secondary) }
                        Text(d.outlet).font(Theme.monoSmall).foregroundStyle(d.condition == .healthy ? Theme.secondary : Theme.color(d.condition))
                    }.frame(height: 22)
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            if let last = store.events.last(where: { if case .outletSwitch = $0.kind { return true }; return false }) {
                Divider().overlay(Theme.border)
                VStack(alignment: .leading, spacing: 3) {
                    Eyebrow(text: "Last switch · \(relative(last.timestamp, now: store.clock))")
                    Text(last.message).font(Theme.monoSmall).foregroundStyle(Theme.secondary).lineLimit(1)
                }.padding(14)
            }
            Divider().overlay(Theme.border)
            VStack(spacing: 2) {
                row("Open mac-sdn", "macwindow") {
                    openWindow(id: "main")
                    NSApp.activate()
                }
                row(store.helperInstalled ? "Up (TUN)" : "Up (TUN) in Terminal…", "play.fill",
                    enabled: (mode == .off || mode == .local) && !store.isSupervising("up")) { store.up() }
                row("Local mode", "laptopcomputer", enabled: mode == .off && !store.isSupervising("local")) { store.startLocal() }
                row("Off", "stop.fill", enabled: mode != nil && mode != .off, destructive: true) { Task { await store.off() } }
                row("Refresh", "arrow.clockwise") { Task { await store.refreshNow() } }
                row("Open rules file", "doc.text") { store.openRules() }
            }.padding(6)
            Divider().overlay(Theme.border)
            HStack {
                Button("Settings…") { openSettings(); NSApp.activate() }.buttonStyle(.vercel(.ghost, compact: true))
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }.buttonStyle(.vercel(.ghost, compact: true))
            }.padding(6)
        }
        .frame(width: 300)
        .background(Theme.background)
    }

    private func row(_ title: String, _ icon: String, enabled: Bool = true, destructive: Bool = false,
                     _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon).font(.system(size: 11)).frame(width: 16)
                    .foregroundStyle(destructive ? Theme.red : Theme.secondary)
                Text(title).font(.system(size: 13)).foregroundStyle(destructive ? Theme.red : Theme.text)
                Spacer()
            }
            .padding(.horizontal, 8).frame(height: 28).contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(!enabled).opacity(enabled ? 1 : 0.35)
    }
}
