import Foundation

/// Live traffic from sing-box's local Clash API (`GET /connections` on 127.0.0.1, bearer secret from
/// generated/live.json). Read-only: the app never calls the API's write endpoints for monitoring.
public struct TrafficSnapshot: Decodable, Equatable, Sendable {
    public struct Connection: Decodable, Equatable, Sendable, Identifiable {
        public struct Metadata: Decodable, Equatable, Sendable {
            public var host: String
            public var destinationIP: String
            public var destinationPort: String
            public var network: String
            public var type: String?
            public init(host: String, destinationIP: String, destinationPort: String, network: String, type: String?) {
                self.host = host; self.destinationIP = destinationIP; self.destinationPort = destinationPort
                self.network = network; self.type = type
            }
        }
        public var id: String
        public var metadata: Metadata
        public var upload: Int64
        public var download: Int64
        public var start: String
        /// Innermost outbound first: ["iphone", "dest-github"] means destination github, via iphone.
        public var chains: [String]
        public var rule: String

        public init(id: String, metadata: Metadata, upload: Int64, download: Int64, start: String, chains: [String], rule: String) {
            self.id = id; self.metadata = metadata; self.upload = upload; self.download = download
            self.start = start; self.chains = chains; self.rule = rule
        }

        /// The outlet that carries the bytes (direct, iphone, warp, ap01).
        public var outlet: String { chains.first ?? "?" }
        /// The netsw destination whose rule matched, or nil for everything else (routed by `final`).
        public var destination: String? {
            chains.first { $0.hasPrefix("dest-") }.map { String($0.dropFirst(5)) }
        }
        public var label: String { metadata.host.isEmpty ? "\(metadata.destinationIP):\(metadata.destinationPort)" : metadata.host }
    }

    public var downloadTotal: Int64
    public var uploadTotal: Int64
    public var connections: [Connection]

    public init(downloadTotal: Int64, uploadTotal: Int64, connections: [Connection]) {
        self.downloadTotal = downloadTotal; self.uploadTotal = uploadTotal; self.connections = connections
    }

    public static func parse(_ data: Data) throws -> TrafficSnapshot {
        try JSONDecoder().decode(TrafficSnapshot.self, from: data)
    }
}

/// Where the API is and its secret, from generated/live.json (owned by you, 0600).
public struct TrafficEndpoint: Equatable, Sendable {
    public var url: URL
    public var secret: String

    public static func read(root: URL) throws -> TrafficEndpoint {
        let data = try Data(contentsOf: root.appendingPathComponent("generated/live.json"))
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let api = (json?["experimental"] as? [String: Any])?["clash_api"] as? [String: Any]
        guard let controller = api?["external_controller"] as? String, controller.hasPrefix("127.0.0.1:"),
              let url = URL(string: "http://\(controller)/connections") else {
            throw NetswError.parse("live.json has no local clash_api")
        }
        return TrafficEndpoint(url: url, secret: api?["secret"] as? String ?? "")
    }

    public func fetch() async throws -> TrafficSnapshot {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 2)
        request.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw NetswError.command("sing-box API refused") }
        return try TrafficSnapshot.parse(data)
    }
}

public struct Rate: Equatable, Sendable {
    public var up: Double = 0
    public var down: Double = 0
    public init(up: Double = 0, down: Double = 0) { self.up = up; self.down = down }
    public var total: Double { up + down }
}

/// Turns successive snapshots into rates: overall, per outlet, per destination and per connection.
public struct TrafficMeter: Equatable, Sendable {
    public struct Sample: Equatable, Sendable { public var time: Date; public var rate: Rate }
    public struct Group: Equatable, Sendable, Identifiable {
        public var id: String
        public var rate = Rate()
        public var connections = 0
        public var bytes: Int64 = 0
    }
    public struct Flow: Equatable, Sendable, Identifiable {
        public var id: String { connection.id }
        public var connection: TrafficSnapshot.Connection
        public var rate: Rate
    }

    public private(set) var latest: TrafficSnapshot?
    public private(set) var rate = Rate()
    public private(set) var history: [Sample] = []
    public private(set) var byOutlet: [Group] = []
    public private(set) var byDestination: [String: Group] = [:]
    public private(set) var flows: [Flow] = []
    public var historyLimit: Int
    private var lastTime: Date?

    public init(historyLimit: Int = 300) { self.historyLimit = historyLimit }

    public mutating func record(_ snap: TrafficSnapshot, at time: Date) {
        let previous = latest
        let dt = lastTime.map { time.timeIntervalSince($0) } ?? 0
        let old = Dictionary((previous?.connections ?? []).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        func perSecond(_ delta: Int64) -> Double { dt > 0 ? Double(max(0, delta)) / dt : 0 }

        // Totals only grow while sing-box runs; a drop means it restarted, so skip that interval.
        if let p = previous, dt > 0, snap.downloadTotal >= p.downloadTotal, snap.uploadTotal >= p.uploadTotal {
            rate = Rate(up: perSecond(snap.uploadTotal - p.uploadTotal), down: perSecond(snap.downloadTotal - p.downloadTotal))
        } else {
            rate = Rate()
        }
        flows = snap.connections.map { c in
            let o = old[c.id]
            return Flow(connection: c, rate: o.map { Rate(up: perSecond(c.upload - $0.upload), down: perSecond(c.download - $0.download)) } ?? Rate())
        }
        .sorted { ($0.rate.total, $0.connection.download + $0.connection.upload) > ($1.rate.total, $1.connection.download + $1.connection.upload) }

        var outlets: [String: Group] = [:]
        var dests: [String: Group] = [:]
        for f in flows {
            let c = f.connection
            outlets[c.outlet, default: Group(id: c.outlet)].add(f)
            if let d = c.destination { dests[d, default: Group(id: d)].add(f) }
        }
        byOutlet = outlets.values.sorted { ($0.rate.total, $0.connections) > ($1.rate.total, $1.connections) }
        byDestination = dests
        if previous != nil {
            history.append(Sample(time: time, rate: rate))
            if history.count > historyLimit { history.removeFirst(history.count - historyLimit) }
        }
        latest = snap
        lastTime = time
    }

    public mutating func reset() { self = TrafficMeter(historyLimit: historyLimit) }
}

extension TrafficMeter.Group {
    mutating func add(_ f: TrafficMeter.Flow) {
        connections += 1
        rate.up += f.rate.up
        rate.down += f.rate.down
        bytes += f.connection.upload + f.connection.download
    }
}

public enum ByteFormat {
    /// 1.2 MB, 830 KB, 12 B (decimal units, like Activity Monitor's network tab).
    public static func bytes(_ n: Double) -> String {
        let units = ["B", "KB", "MB", "GB", "TB"]
        var v = n, i = 0
        while v >= 1000 && i < units.count - 1 { v /= 1000; i += 1 }
        return i == 0 ? "\(Int(v)) B" : String(format: v < 10 ? "%.1f %@" : "%.0f %@", v, units[i])
    }
    public static func rate(_ n: Double) -> String { "\(bytes(n))/s" }
}
