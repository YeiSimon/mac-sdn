import Foundation

/// The first line of `netsw status`.
public enum Mode: Equatable, Sendable {
    case tun
    case local
    case starting
    case off
    case shutdownUnverified
    case unknown(String)

    public var isRunning: Bool {
        switch self {
        case .tun, .local, .starting: true
        default: false
        }
    }

    public var label: String {
        switch self {
        case .tun: "Running · TUN"
        case .local: "Running · Local"
        case .starting: "Starting"
        case .off: "Off"
        case .shutdownUnverified: "Shutdown unverified"
        case .unknown(let raw): raw
        }
    }
}

/// `healthy` in status.json: a list of outlets, the string "pending" before the first check,
/// or null when DNS is unavailable or the answer is private.
public enum Health: Equatable, Sendable {
    case outlets([String])
    case pending
    case unavailable

    public var outlets: [String] {
        if case .outlets(let list) = self { return list }
        return []
    }
}

public struct DestinationStatus: Equatable, Sendable, Identifiable {
    public var id: String { name }
    public let name: String
    public let outlet: String
    public let health: Health
    public let pin: String?

    public init(name: String, outlet: String, health: Health, pin: String?) {
        self.name = name
        self.outlet = outlet
        self.health = health
        self.pin = pin
    }

    /// Per-destination condition used for colors and the timeline.
    public var condition: Condition {
        switch health {
        case .pending: return .unknown
        case .unavailable: return .down
        case .outlets(let list):
            if list.isEmpty { return .down }
            if !list.contains(outlet) { return .degraded }
            // Serving, but not on the preferred (first-listed, normally direct) path.
            if outlet != "direct" && pin == nil { return .degraded }
            return .healthy
        }
    }
}

public enum Condition: String, Codable, Sendable, CaseIterable {
    case healthy, degraded, down, unknown
}

public struct Status: Equatable, Sendable {
    public let mode: Mode
    /// In the order netsw printed them (status.json key order).
    public let destinations: [DestinationStatus]
    public let savedPins: [String: String]

    public init(mode: Mode, destinations: [DestinationStatus], savedPins: [String: String]) {
        self.mode = mode
        self.destinations = destinations
        self.savedPins = savedPins
    }
}

public struct LogEvent: Equatable, Sendable, Identifiable {
    public enum Kind: Equatable, Sendable {
        /// `<dest> <from> -> <to> (<reason>)`
        case outletSwitch(dest: String, from: String, to: String, reason: String)
        case started(String)
        case stopped
        case other
    }

    public var id: String { "\(timestamp.timeIntervalSince1970)-\(line)" }
    public let timestamp: Date
    public let message: String
    public let kind: Kind
    public let line: Int

    public init(timestamp: Date, message: String, kind: Kind, line: Int) {
        self.timestamp = timestamp
        self.message = message
        self.kind = kind
        self.line = line
    }

    public var isFailure: Bool {
        if case .outletSwitch(_, _, _, let reason) = kind, reason == "all failed" { return true }
        return message.contains("failed") || message.contains("unverified")
    }
}

/// Overall state for the menu-bar dot.
public enum Overall: String, Sendable {
    /// TUN running and every destination served by a healthy preferred outlet.
    case green
    /// Running, but local mode, starting, pending checks, or some destination on a fallback / failed path.
    case amber
    /// Shutdown unverified, netsw errors, or every destination down.
    case red
    /// netsw is off (a deliberate state, shown neutral).
    case off

    public static func from(status: Status?, error: Bool) -> Overall {
        guard let status else { return error ? .red : .off }
        if error { return .red }
        switch status.mode {
        case .off: return .off
        case .shutdownUnverified, .unknown: return .red
        case .starting: return .amber
        case .tun, .local:
            let conds = status.destinations.map(\.condition)
            if !conds.isEmpty && conds.allSatisfy({ $0 == .down }) { return .red }
            if status.mode == .local { return .amber }
            return conds.allSatisfy({ $0 == .healthy }) ? .green : .amber
        }
    }
}
