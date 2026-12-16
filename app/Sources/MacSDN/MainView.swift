import NetswKit
import SwiftUI

/// True when rendering screenshots with ImageRenderer (no scroll views, no AppKit-backed controls).
/// (A classic key: the @Entry macro plugin ships only with Xcode, not the Command Line Tools.)
private struct SnapshotKey: EnvironmentKey { static let defaultValue = false }

extension EnvironmentValues {
    var isSnapshot: Bool {
        get { self[SnapshotKey.self] }
        set { self[SnapshotKey.self] = newValue }
    }
}

struct MainView: View {
    @Environment(Store.self) private var store
    @Environment(\.isSnapshot) private var isSnapshot
    @State private var showRules = false
    @State private var rulesStartAdding = false
    @State private var showDryRun = false
    @State private var confirmOff = false

    var body: some View {
        Group {
            if isSnapshot {
                content
            } else {
                ScrollView { content }
            }
        }
        .background(Theme.background)
        .overlay(alignment: .bottom) { NoticeView() }
        .sheet(isPresented: $showRules) { RulesSheet(startAdding: rulesStartAdding) }
        .sheet(isPresented: $showDryRun) { DryRunSheet() }
        .sheet(item: Binding(get: { store.output }, set: { store.output = $0 })) { OutputSheet(output: $0) }
        .confirmationDialog("Stop mac-sdn?", isPresented: $confirmOff) {
            Button("Stop (netsw off)", role: .destructive) { Task { await store.off() } }
        } message: {
            Text("Runs `netsw off`: the controller stops, the TUN supervisor exits and sing-box releases its routes.")
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 24) {
            Header(openRules: { adding in rulesStartAdding = adding; showRules = true },
                   showDryRun: $showDryRun, confirmOff: $confirmOff)
            if let err = store.statusError { ErrorBanner(title: "netsw status failed", text: err) }
            if store.mode == .shutdownUnverified {
                ErrorBanner(title: "Shutdown unverified: do not restart blindly",
                            text: "Check Activity Monitor for this checkout's sing-box (generated/live.json) and SSH master (generated/ap.sock), quit only those, verify routes, then clear generated/unclean. See the netsw README, \"Advanced launcher and rollback\".")
            }
            Overview()
            TrafficCard()
            DestinationsCard()
            TimelineCard()
            HStack(alignment: .top, spacing: 24) {
                LogCard()
                if store.localProcessRunning || !store.localOutput.isEmpty { LocalOutputCard().frame(width: 360) }
            }
        }
        .padding(32)
        .frame(minWidth: 980, maxWidth: .infinity, alignment: .topLeading)
    }
}

private struct Header: View {
    @Environment(Store.self) private var store
    @Environment(\.openSettings) private var openSettings
    let openRules: (Bool) -> Void
    @Binding var showDryRun: Bool
    @Binding var confirmOff: Bool
    @State private var showMore = false

    var body: some View {
        let mode = store.mode
        HStack(alignment: .center, spacing: 12) {
            HStack(spacing: 10) {
                RoundedRectangle(cornerRadius: 5).fill(Theme.text).frame(width: 22, height: 22)
                    .overlay(Dot(color: Theme.color(store.overall), size: 8))
                Text("mac-sdn").font(Theme.title).foregroundStyle(Theme.text)
            }
            Pill(text: mode?.label ?? (store.statusError == nil ? "Loading" : "Unavailable"),
                 color: Theme.color(store.overall), mono: false)
            if let updated = store.lastUpdated {
                Text("Updated \(relative(updated, now: store.clock))").font(.system(size: 12)).foregroundStyle(Theme.tertiary)
            }
            Spacer()
            Button { Task { await store.refreshNow() } } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                .buttonStyle(.vercel(.ghost)).labelStyle(.iconOnly).help("Refresh now")
            Button { openRules(false) } label: { Text("Rules") }.buttonStyle(.vercel)
                .help("View and edit destinations and intranet suffixes")
            Button { showMore.toggle() } label: { HStack(spacing: 4) { Text("More"); Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)) } }
                .buttonStyle(.vercel)
                .popover(isPresented: $showMore, arrowEdge: .bottom) {
                    MoreMenu(openRules: openRules, showDryRun: $showDryRun, dismiss: { showMore = false }, openSettings: { openSettings() })
                }
            Button { store.startLocal() } label: { Text("Local") }
                .buttonStyle(.vercel)
                .disabled(mode != .off || store.isSupervising("local"))
                .help("Run `netsw local` (no system routing) supervised by this app")
            Button { confirmOff = true } label: { if store.isBusy("off") { Spinner() } else { Text("Off") } }
                .buttonStyle(.vercel(.danger))
                .disabled(mode == nil || mode == .off)
                .help("Stop with `netsw off`")
            Button { store.up() } label: { Text("Up") }
                .buttonStyle(.vercelPrimary)
                .disabled(!(mode == .off || mode == .local) || store.isSupervising("up"))
                .help(store.helperInstalled ? "Start the Wi-Fi + iPhone TUN (`netsw up`) in the background"
                                            : "Open Terminal and run `netsw up` (Wi-Fi + iPhone TUN, asks for your password there)")
        }
    }
}

private struct MoreMenu: View {
    @Environment(Store.self) private var store
    let openRules: (Bool) -> Void
    @Binding var showDryRun: Bool
    let dismiss: () -> Void
    let openSettings: () -> Void

    var body: some View {
        let mode = store.mode
        VStack(alignment: .leading, spacing: 2) {
            item("Preflight (up --check)", "checkmark.shield") { Task { await store.upCheck() } }
            item("Test links", "point.3.connected.trianglepath.dotted", enabled: mode == .off) { Task { await store.testLinks() } }
            item("Dry run…", "wand.and.stars") { showDryRun = true }
            Divider().padding(.vertical, 4)
            item("Add destination…", "plus") { openRules(true) }
            item("Open rules file", "doc.text") { store.openRules() }
            item("Reveal checkout in Finder", "folder") { store.revealCheckout() }
            Divider().padding(.vertical, 4)
            item("Settings…", "gearshape") { openSettings() }
        }
        .padding(8).frame(width: 260)
    }

    private func item(_ title: String, _ icon: String, enabled: Bool = true, _ action: @escaping () -> Void) -> some View {
        Button { dismiss(); action() } label: {
            HStack(spacing: 10) {
                Image(systemName: icon).frame(width: 16).foregroundStyle(Theme.secondary)
                Text(title).foregroundStyle(Theme.text)
                Spacer()
            }
            .font(.system(size: 13)).padding(.horizontal, 8).frame(height: 28).contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(!enabled).opacity(enabled ? 1 : 0.4)
    }
}

struct ErrorBanner: View {
    let title: String
    let text: String
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Dot(color: Theme.red).padding(.top, 5)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text)
                Text(text).font(Theme.mono).foregroundStyle(Theme.secondary).textSelection(.enabled)
            }
            Spacer()
        }
        .padding(14)
        .background(Theme.red.opacity(0.08))
        .overlay(RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(Theme.red.opacity(0.4), lineWidth: 1))
    }
}

private struct Overview: View {
    @Environment(Store.self) private var store

    var body: some View {
        let dests = store.destinations
        let healthy = dests.filter { $0.condition == .healthy }.count
        let pins = store.status?.savedPins ?? [:]
        let lastSwitch = store.lastSwitches.values.max { $0.timestamp < $1.timestamp }
        HStack(spacing: 16) {
            metric("Status") {
                HStack(spacing: 10) {
                    Dot(color: Theme.color(store.overall), size: 10, glow: true)
                    Text(store.overall.title).font(Theme.metric).foregroundStyle(Theme.text)
                }
            } detail: { Text(store.mode?.label ?? "—") }
            metric("Destinations") {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text("\(healthy)").font(Theme.metric).foregroundStyle(Theme.text)
                    Text("/ \(dests.count) healthy").font(.system(size: 13)).foregroundStyle(Theme.secondary)
                }
            } detail: {
                let degraded = dests.filter { $0.condition == .degraded }.count
                let down = dests.filter { $0.condition == .down }.count
                Text(dests.isEmpty ? "No live status" : "\(degraded) on fallback · \(down) down")
            }
            metric("Pins") {
                Text("\(pins.count)").font(Theme.metric).foregroundStyle(Theme.text)
            } detail: {
                Text(pins.isEmpty ? "Automatic selection" : pins.sorted { $0.key < $1.key }.map { "\($0.key) → \($0.value)" }.joined(separator: ", "))
            }
            metric("Last switch") {
                Text(lastSwitch.map { relative($0.timestamp, now: store.clock) } ?? "—").font(Theme.metric).foregroundStyle(Theme.text)
            } detail: { Text(lastSwitch?.message ?? "No switches in log").lineLimit(1) }
        }
    }

    private func metric<V: View, D: View>(_ title: String, @ViewBuilder value: () -> V, @ViewBuilder detail: () -> D) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                Eyebrow(text: title)
                value()
                detail().font(.system(size: 12)).foregroundStyle(Theme.secondary).lineLimit(1).truncationMode(.tail)
            }
        }
    }
}

// MARK: Destinations

private struct DestinationsCard: View {
    @Environment(Store.self) private var store

    var body: some View {
        Card(padding: 0) {
            VStack(spacing: 0) {
                SectionHeader(title: "Destinations", subtitle: "Current outlet and health per resource from `netsw status`")
                    .padding(20)
                Divider().overlay(Theme.border)
                row(header: true)
                if store.destinations.isEmpty {
                    Text(store.mode == .off ? "netsw is off. Start it with Up (TUN) or Local." : "Waiting for the first health check…")
                        .font(.system(size: 13)).foregroundStyle(Theme.secondary)
                        .frame(maxWidth: .infinity).padding(28)
                } else {
                    ForEach(store.destinations) { d in
                        Divider().overlay(Theme.border)
                        DestinationRow(dest: d, lastSwitch: store.lastSwitches[d.name])
                    }
                }
            }
        }
    }

    private func row(header: Bool) -> some View {
        HStack(spacing: 0) {
            Eyebrow(text: "Destination").frame(width: 170, alignment: .leading)
            Eyebrow(text: "Outlet").frame(width: 120, alignment: .leading)
            Eyebrow(text: "Healthy outlets").frame(width: 170, alignment: .leading)
            Eyebrow(text: "Pin").frame(width: 90, alignment: .leading)
            Eyebrow(text: "Traffic").frame(width: 140, alignment: .leading)
            Eyebrow(text: "Last switch").frame(minWidth: 140, alignment: .leading)
            Spacer()
        }
        .padding(.horizontal, 20).frame(height: 34)
        .background(Theme.raised.opacity(0.5))
    }
}

private struct DestinationRow: View {
    @Environment(Store.self) private var store
    let dest: DestinationStatus
    let lastSwitch: LogEvent?
    @State private var showPin = false
    @State private var confirmRemove = false

    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: 10) {
                Dot(color: Theme.color(dest.condition))
                Text(dest.name).font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.text)
            }.frame(width: 170, alignment: .leading)
            Text(dest.outlet).font(Theme.mono).foregroundStyle(dest.condition == .healthy ? Theme.text : Theme.color(dest.condition))
                .frame(width: 120, alignment: .leading)
            healthView.frame(width: 170, alignment: .leading)
            Group {
                if let pin = dest.pin { Pill(text: pin) } else { Text("auto").font(Theme.monoSmall).foregroundStyle(Theme.tertiary) }
            }.frame(width: 90, alignment: .leading)
            trafficView.frame(width: 140, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                if let e = lastSwitch {
                    Text(relative(e.timestamp, now: store.clock)).font(.system(size: 12)).foregroundStyle(Theme.text)
                    Text(switchSummary(e)).font(Theme.monoSmall).foregroundStyle(Theme.tertiary).lineLimit(1)
                } else {
                    Text("—").font(.system(size: 12)).foregroundStyle(Theme.tertiary)
                }
            }.frame(minWidth: 140, alignment: .leading)
            Spacer(minLength: 12)
            actions
        }
        .padding(.horizontal, 20).frame(height: 52)
        .confirmationDialog("Remove \(dest.name)?", isPresented: $confirmRemove) {
            Button("Remove (netsw remove \(dest.name))", role: .destructive) { Task { await store.remove(dest.name) } }
        } message: { Text("Deletes the destination from rules.local.yaml. A running netsw applies it within seconds.") }
    }

    @ViewBuilder private var trafficView: some View {
        if let g = store.traffic.byDestination[dest.name] {
            VStack(alignment: .leading, spacing: 2) {
                Text("↓\(ByteFormat.rate(g.rate.down))").font(Theme.monoSmall).foregroundStyle(Theme.text)
                Text("\(g.connections) conn · \(ByteFormat.bytes(Double(g.bytes)))").font(Theme.monoSmall).foregroundStyle(Theme.tertiary)
            }
        } else {
            Text(store.traffic.latest == nil ? "—" : "idle").font(Theme.monoSmall).foregroundStyle(Theme.tertiary)
        }
    }

    @ViewBuilder private var healthView: some View {
        switch dest.health {
        case .pending: Text("pending").font(Theme.monoSmall).foregroundStyle(Theme.tertiary)
        case .unavailable: Text("DNS unavailable").font(Theme.monoSmall).foregroundStyle(Theme.red)
        case .outlets(let list) where list.isEmpty: Text("none").font(Theme.monoSmall).foregroundStyle(Theme.red)
        case .outlets(let list):
            HStack(spacing: 6) { ForEach(list, id: \.self) { Pill(text: $0) } }
        }
    }

    private var actions: some View {
        HStack(spacing: 6) {
            if dest.pin != nil {
                Button("Unpin") { Task { await store.unpin(dest.name) } }.buttonStyle(.vercel(.secondary, compact: true))
            } else {
                Button("Pin") { showPin = true }.buttonStyle(.vercel(.secondary, compact: true))
                    .popover(isPresented: $showPin, arrowEdge: .bottom) { pinChooser }
            }
            Button("Check") { Task { await store.check(dest.name) } }
                .buttonStyle(.vercel(.secondary, compact: true))
                .disabled(store.mode != .local)
                .help("`netsw check` sends one HTTPS HEAD through the active selector (local mode only)")
            Button { confirmRemove = true } label: { Image(systemName: "trash") }
                .buttonStyle(.vercel(.ghost, compact: true)).help("Remove destination")
        }
    }

    private var pinChooser: some View {
        let known = Set(store.destinations.flatMap { $0.health.outlets + [$0.outlet] }).union(["direct", "iphone"])
        return VStack(alignment: .leading, spacing: 2) {
            Text("Pin \(dest.name) to").font(Theme.label).foregroundStyle(Theme.secondary).padding(.horizontal, 8).padding(.bottom, 4)
            ForEach(known.sorted(), id: \.self) { outlet in
                Button {
                    showPin = false
                    Task { await store.pin(dest.name, outlet) }
                } label: {
                    HStack {
                        Dot(color: dest.health.outlets.contains(outlet) ? Theme.green : Theme.gray, size: 6)
                        Text(outlet).font(Theme.mono).foregroundStyle(Theme.text)
                        Spacer()
                        if !dest.health.outlets.contains(outlet) { Text("unhealthy").font(.system(size: 10)).foregroundStyle(Theme.tertiary) }
                    }
                    .padding(.horizontal, 8).frame(height: 26).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }.padding(8).frame(width: 220)
    }

    private func switchSummary(_ e: LogEvent) -> String {
        if case .outletSwitch(_, let from, let to, let reason) = e.kind { return "\(from) → \(to) · \(reason)" }
        return e.message
    }
}

// MARK: Timeline

private struct TimelineCard: View {
    @Environment(Store.self) private var store

    var body: some View {
        @Bindable var store = store
        Card {
            VStack(alignment: .leading, spacing: 16) {
                SectionHeader(title: "Health history",
                              subtitle: "Observed every poll while the app runs, earlier history rebuilt from switch.log") {
                    Segmented(items: TimeWindow.allCases, selection: $store.window) { $0.rawValue }
                }
                let names = store.destinationNames
                if names.isEmpty {
                    Text("No history yet.").font(.system(size: 13)).foregroundStyle(Theme.secondary)
                } else {
                    VStack(spacing: 8) {
                        ForEach(names, id: \.self) { name in
                            HStack(spacing: 12) {
                                Text(name).font(Theme.monoSmall).foregroundStyle(Theme.secondary)
                                    .frame(width: 120, alignment: .leading).lineLimit(1)
                                TimelineTrack(segments: store.segments(for: name),
                                              from: store.clock.addingTimeInterval(-store.window.seconds), to: store.clock)
                            }
                        }
                        HStack(spacing: 12) {
                            Spacer().frame(width: 120)
                            HStack {
                                Text(clockTime(store.clock.addingTimeInterval(-store.window.seconds), seconds: false))
                                Spacer()
                                Text(clockTime(store.clock.addingTimeInterval(-store.window.seconds / 2), seconds: false))
                                Spacer()
                                Text("now")
                            }.font(Theme.monoSmall).foregroundStyle(Theme.tertiary)
                        }
                    }
                    HStack(spacing: 16) {
                        ForEach(Condition.allCases, id: \.self) { c in
                            HStack(spacing: 6) {
                                RoundedRectangle(cornerRadius: 2).fill(Theme.color(c)).frame(width: 10, height: 10)
                                Text(c.title).font(.system(size: 11)).foregroundStyle(Theme.secondary)
                            }
                        }
                    }
                }
            }
        }
    }
}

private struct TimelineTrack: View {
    let segments: [Segment]
    let from: Date
    let to: Date

    var body: some View {
        GeometryReader { geo in
            let span = max(1, to.timeIntervalSince(from))
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 3).fill(Theme.raised)
                ForEach(Array(segments.enumerated()), id: \.offset) { _, s in
                    let x = geo.size.width * s.start.timeIntervalSince(from) / span
                    let w = max(1.5, geo.size.width * s.end.timeIntervalSince(s.start) / span)
                    Rectangle().fill(Theme.color(s.condition).opacity(s.condition == .unknown ? 0.5 : 0.9))
                        .frame(width: w).offset(x: x)
                        .help("\(s.condition.title)\(s.outlet.map { " via \($0)" } ?? "") · \(clockTime(s.start)) – \(clockTime(s.end))")
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 3))
        }
        .frame(height: 14)
    }
}

// MARK: Log

private enum LogFilter: String, CaseIterable, Identifiable {
    case all = "All", switches = "Switches", problems = "Problems"
    var id: String { rawValue }
}

private struct LogCard: View {
    @Environment(Store.self) private var store
    @Environment(\.isSnapshot) private var isSnapshot
    @State private var filter: LogFilter = .all

    var body: some View {
        Card(padding: 0) {
            VStack(alignment: .leading, spacing: 0) {
                SectionHeader(title: "Events", subtitle: "Tail of `netsw log` (generated/switch.log), newest first") {
                    Segmented(items: LogFilter.allCases, selection: $filter) { $0.rawValue }
                }.padding(20)
                Divider().overlay(Theme.border)
                let events = filtered
                if events.isEmpty {
                    Text("No events.").font(.system(size: 13)).foregroundStyle(Theme.secondary).padding(20)
                } else if isSnapshot {
                    lines(Array(events.prefix(14)))
                } else {
                    ScrollView { lines(events) }.frame(height: 320)
                }
            }
        }
    }

    private var filtered: [LogEvent] {
        let all = store.events.reversed()
        switch filter {
        case .all: return Array(all)
        case .switches: return all.filter { if case .outletSwitch = $0.kind { return true }; return false }
        case .problems: return all.filter(\.isFailure)
        }
    }

    private func lines(_ events: [LogEvent]) -> some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(events) { e in
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(dayTime(e.timestamp)).foregroundStyle(Theme.tertiary).frame(width: 120, alignment: .leading)
                    Dot(color: color(e), size: 6).alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
                    Text(e.message).foregroundStyle(Theme.text).textSelection(.enabled)
                    Spacer(minLength: 0)
                }
                .font(Theme.mono)
                .padding(.horizontal, 20).padding(.vertical, 5)
            }
        }.padding(.vertical, 8)
    }

    private func color(_ e: LogEvent) -> Color {
        if e.isFailure { return Theme.red }
        switch e.kind {
        case .outletSwitch(_, _, let to, let reason): return to == "direct" || reason == "pinned" ? Theme.green : Theme.amber
        case .started: return Theme.green
        case .stopped: return Theme.gray
        case .other: return Theme.tertiary
        }
    }
}

private struct LocalOutputCard: View {
    @Environment(Store.self) private var store
    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                SectionHeader(title: "netsw \(store.outputCommand)",
                              subtitle: store.isSupervising(store.outputCommand) ? "Running in the background, supervised by this app" : "Exited")
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(store.localOutput.suffix(16).enumerated()), id: \.offset) { _, line in
                        Text(line).font(Theme.monoSmall).foregroundStyle(Theme.secondary).lineLimit(2)
                    }
                }
            }
        }
    }
}

struct NoticeView: View {
    @Environment(Store.self) private var store
    var body: some View {
        if let n = store.notice {
            HStack(spacing: 10) {
                Dot(color: n.isError ? Theme.red : Theme.green)
                Text(n.text).font(.system(size: 13)).foregroundStyle(Theme.text).lineLimit(3).textSelection(.enabled)
                Button { store.notice = nil } label: { Image(systemName: "xmark") }.buttonStyle(.vercel(.ghost, compact: true))
            }
            .padding(.leading, 14).padding(.vertical, 6).padding(.trailing, 6)
            .background(Theme.surface)
            .overlay(RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(Theme.borderStrong, lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: Theme.radius))
            .shadow(color: .black.opacity(0.3), radius: 16, y: 8)
            .padding(20).frame(maxWidth: 640)
            .task(id: n.id) {
                try? await Task.sleep(for: .seconds(n.isError ? 12 : 5))
                if store.notice?.id == n.id { store.notice = nil }
            }
        }
    }
}
