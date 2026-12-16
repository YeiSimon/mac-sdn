import Foundation
import Testing
@testable import NetswKit

@Suite struct TrafficTests {
    // Shape recorded from sing-box 1.14.9 GET /connections (hosts replaced with examples).
    static func snapshot(_ down: Int64, _ up: Int64, _ conns: [(String, String, [String], Int64, Int64)]) -> Data {
        let rows = conns.map { id, host, chains, d, u in
            """
            {"chains": [\(chains.map { "\"\($0)\"" }.joined(separator: ", "))], "download": \(d), "id": "\(id)",
             "metadata": {"destinationIP": "203.0.113.7", "destinationPort": "443", "dnsMode": "normal", "host": "\(host)",
             "network": "tcp", "processPath": "", "sourceIP": "172.31.255.1", "sourcePort": "63035", "type": "tun/tun"},
             "rule": "final", "rulePayload": "", "start": "2026-12-16T14:36:23.009392+08:00", "upload": \(u)}
            """
        }
        return Data("""
        {"downloadTotal": \(down), "memory": 18161664, "uploadTotal": \(up), "connections": [\(rows.joined(separator: ","))]}
        """.utf8)
    }

    @Test func parsesConnections() throws {
        let s = try TrafficSnapshot.parse(Self.snapshot(100, 50, [("a", "www.demo.example.com", ["iphone", "dest-example-www"], 10, 5)]))
        let c = try #require(s.connections.first)
        #expect(c.outlet == "iphone" && c.destination == "example-www" && c.label == "www.demo.example.com")
        #expect(s.downloadTotal == 100 && s.uploadTotal == 50)
    }

    @Test func ratesPerOutletDestinationAndFlow() throws {
        var m = TrafficMeter()
        let t0 = Date(timeIntervalSince1970: 1000)
        m.record(try .parse(Self.snapshot(1000, 500, [("a", "github.com", ["direct", "dest-github"], 100, 10),
                                                       ("b", "news.example", ["direct"], 0, 0)])), at: t0)
        #expect(m.rate == Rate() && m.history.isEmpty)
        m.record(try .parse(Self.snapshot(3000, 900, [("a", "github.com", ["direct", "dest-github"], 1100, 210),
                                                       ("b", "news.example", ["direct"], 500, 100),
                                                       ("c", "www.x.example.com", ["iphone", "dest-example-www"], 400, 90)])),
                 at: t0.addingTimeInterval(2))
        #expect(m.rate == Rate(up: 200, down: 1000))
        #expect(m.history.count == 1)
        #expect(m.flows.first?.connection.id == "a")
        #expect(m.flows.first?.rate == Rate(up: 100, down: 500))
        let direct = try #require(m.byOutlet.first { $0.id == "direct" })
        #expect(direct.connections == 2 && direct.rate == Rate(up: 150, down: 750))
        #expect(m.byDestination["github"]?.connections == 1)
        #expect(m.byDestination["example-www"]?.rate == Rate())   // new connection: no rate until next sample
    }

    @Test func restartDoesNotProduceASpike() throws {
        var m = TrafficMeter()
        let t0 = Date(timeIntervalSince1970: 1000)
        m.record(try .parse(Self.snapshot(9_000_000, 9_000_000, [])), at: t0)
        m.record(try .parse(Self.snapshot(100, 100, [])), at: t0.addingTimeInterval(1))
        #expect(m.rate == Rate())
    }

    @Test func formatsBytes() {
        #expect(ByteFormat.bytes(12) == "12 B")
        #expect(ByteFormat.bytes(1_234) == "1.2 KB")
        #expect(ByteFormat.rate(25_600_000) == "26 MB/s")
    }

    @Test func readsEndpointFromLiveJSON() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("traffic-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("generated"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(#"{"experimental": {"clash_api": {"external_controller": "127.0.0.1:19090", "secret": "s3"}}}"#.utf8)
            .write(to: root.appendingPathComponent("generated/live.json"))
        let e = try TrafficEndpoint.read(root: root)
        #expect(e.url.absoluteString == "http://127.0.0.1:19090/connections" && e.secret == "s3")
    }
}

/// Opt-in, read-only: NETSW_LIVE_ROOT=<checkout> scripts/test.sh reads the running sing-box's /connections.
@Suite struct TrafficLiveTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["NETSW_LIVE_ROOT"] != nil))
    func readsRunningSingBox() async throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["NETSW_LIVE_ROOT"]!)
        let endpoint = try TrafficEndpoint.read(root: root)
        var meter = TrafficMeter()
        meter.record(try await endpoint.fetch(), at: Date())
        try await Task.sleep(for: .seconds(1))
        meter.record(try await endpoint.fetch(), at: Date())
        let s = try #require(meter.latest)
        print("live: \(s.connections.count) connections, down \(ByteFormat.rate(meter.rate.down)), up \(ByteFormat.rate(meter.rate.up)), outlets \(meter.byOutlet.map { "\($0.id)=\($0.connections)" }), destinations \(meter.byDestination.keys.sorted())")
        #expect(s.downloadTotal > 0)
    }
}
