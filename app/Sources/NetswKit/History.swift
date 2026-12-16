import Foundation

/// netsw keeps no health history, so the app records one: a change-only list of per-destination conditions
/// observed at each poll, plus segments reconstructed from switch.log for time before the app was running.
public struct HealthSample: Codable, Equatable, Sendable {
    public let time: Date
    public let condition: Condition
    public let outlet: String?

    public init(time: Date, condition: Condition, outlet: String?) {
        self.time = time
        self.condition = condition
        self.outlet = outlet
    }
}

public struct HealthHistory: Codable, Equatable, Sendable {
    public private(set) var samples: [String: [HealthSample]] = [:]
    public var maxPerDestination = 2000

    public init() {}

    /// Records the status; appends only when a destination's condition or outlet changes.
    /// When netsw is not running every known destination becomes `.unknown`.
    public mutating func record(_ status: Status, at time: Date) {
        if status.mode.isRunning {
            for d in status.destinations { append(d.name, HealthSample(time: time, condition: d.condition, outlet: d.outlet)) }
            let seen = Set(status.destinations.map(\.name))
            for name in samples.keys where !seen.contains(name) {
                append(name, HealthSample(time: time, condition: .unknown, outlet: nil))
            }
        } else {
            for name in samples.keys { append(name, HealthSample(time: time, condition: .unknown, outlet: nil)) }
        }
    }

    private mutating func append(_ name: String, _ s: HealthSample) {
        var list = samples[name, default: []]
        if let last = list.last, last.condition == s.condition, last.outlet == s.outlet { return }
        list.append(s)
        if list.count > maxPerDestination { list.removeFirst(list.count - maxPerDestination) }
        samples[name] = list
    }

    public func samples(for name: String) -> [HealthSample] { samples[name] ?? [] }
}

public struct Segment: Equatable, Sendable {
    public let start: Date
    public let end: Date
    public let condition: Condition
    public let outlet: String?
}

public enum Timeline {
    /// Derives samples from switch.log: a switch to a non-direct outlet is a fallback (degraded),
    /// `(all failed)` is down, `(pinned)` is healthy, a return to direct for health is healthy.
    /// `started` marks every destination healthy-on-direct until told otherwise; `controller stopped` unknown.
    public static func samples(fromLog events: [LogEvent], destinations: [String]) -> [String: [HealthSample]] {
        var out: [String: [HealthSample]] = [:]
        func add(_ name: String, _ s: HealthSample) { out[name, default: []].append(s) }
        for e in events {
            switch e.kind {
            case .started:
                for d in destinations { add(d, HealthSample(time: e.timestamp, condition: .healthy, outlet: "direct")) }
            case .stopped:
                for d in destinations { add(d, HealthSample(time: e.timestamp, condition: .unknown, outlet: nil)) }
            case .outletSwitch(let dest, _, let to, let reason):
                let c: Condition
                switch reason {
                case "all failed", "DNS unavailable or private": c = .down
                case "pinned": c = .healthy
                case "iPhone unavailable": c = .degraded
                default: c = to == "direct" ? .healthy : .degraded
                }
                add(dest, HealthSample(time: e.timestamp, condition: c, outlet: to))
            case .other: break
            }
        }
        return out
    }

    /// Merges log-derived and observed samples (observed wins from its first sample on) and clips to a window.
    public static func segments(log: [HealthSample], observed: [HealthSample], from: Date, to: Date) -> [Segment] {
        let cutoff = observed.first?.time ?? .distantFuture
        let merged = log.filter { $0.time < cutoff } + observed
        var segs: [Segment] = []
        for (i, s) in merged.enumerated() {
            let end = i + 1 < merged.count ? merged[i + 1].time : to
            let a = max(s.time, from), b = min(end, to)
            if b > a { segs.append(Segment(start: a, end: b, condition: s.condition, outlet: s.outlet)) }
        }
        return segs
    }

    /// Last outlet switch time per destination.
    public static func lastSwitch(_ events: [LogEvent]) -> [String: LogEvent] {
        var out: [String: LogEvent] = [:]
        for e in events {
            if case .outletSwitch(let dest, _, _, _) = e.kind { out[dest] = e }
        }
        return out
    }
}
