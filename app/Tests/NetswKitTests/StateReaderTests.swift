import Foundation
import Testing
@testable import NetswKit

/// A temporary netsw root with a generated/ directory.
final class TempRoot {
    let url: URL
    var state: URL { url.appendingPathComponent("generated") }
    private var lockFD: Int32 = -1

    init() throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("netsw-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url.appendingPathComponent("generated"), withIntermediateDirectories: true)
    }

    func write(_ name: String, _ text: String) throws {
        try text.write(to: state.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    func append(_ name: String, _ text: String) throws {
        let h = try FileHandle(forWritingTo: state.appendingPathComponent(name))
        try h.seekToEnd()
        try h.write(contentsOf: Data(text.utf8))
        try h.close()
    }

    /// Hold the owner lock like a running controller (flock is per open file description).
    func lockOwner() throws {
        try write("owner", "")
        lockFD = open(state.appendingPathComponent("owner").path, O_RDWR | O_APPEND)
        #expect(flock(lockFD, LOCK_EX | LOCK_NB) == 0)
    }

    func unlockOwner() {
        if lockFD >= 0 { flock(lockFD, LOCK_UN); close(lockFD); lockFD = -1 }
    }

    deinit {
        unlockOwner()
        try? FileManager.default.removeItem(at: url)
    }
}

@Suite struct StateReading {
    let tunLive = #"{"inbounds": [{"type": "tun", "tag": "tun"}, {"type": "http", "tag": "probe-direct"}], "experimental": {"clash_api": {"secret": "x"}}}"#
    let localLive = #"{"inbounds": [{"type": "http", "tag": "apps"}]}"#

    @Test func runningTunMatchesRecordedStatus() throws {
        let root = try TempRoot()
        let recorded = try StatusParser.parse(try fixture("status_tun.txt"))
        let json = try fixture("status_tun.txt").split(separator: "\n")[1]
        try root.lockOwner()
        try root.write("live.json", tunLive)
        try root.write("status.json", String(json))
        let s = try StateReader(root: root.url).status()
        #expect(s == recorded)
    }

    @Test func localStartingAndPins() throws {
        let root = try TempRoot()
        try root.lockOwner()
        #expect(try StateReader(root: root.url).status().mode == .starting)
        try root.write("live.json", localLive)
        try root.write("pins.json", #"{"github": "iphone"}"#)
        let s = try StateReader(root: root.url).status()
        #expect(s.mode == .local)
        #expect(s.savedPins == ["github": "iphone"])
        #expect(s.destinations.isEmpty)
    }

    @Test func staleStatusIsHiddenAfterStop() throws {
        let root = try TempRoot()
        try root.write("owner", "")
        try root.write("live.json", tunLive)
        try root.write("status.json", #"{"github": {"outlet": "iphone", "healthy": ["iphone"], "pin": null}}"#)
        let off = try StateReader(root: root.url).status()
        #expect(off.mode == .off)
        #expect(off.destinations.isEmpty)
        try root.write("unclean", "")
        #expect(try StateReader(root: root.url).status().mode == .shutdownUnverified)
    }

    @Test func missingStateIsOff() throws {
        let root = try TempRoot()
        try FileManager.default.removeItem(at: root.state)
        #expect(try StateReader(root: root.url).status() == Status(mode: .off, destinations: [], savedPins: [:]))
    }

    @Test func badPinsThrowsSoTheClientFallbackRuns() throws {
        let root = try TempRoot()
        try root.write("pins.json", "{not json")
        #expect(throws: (any Error).self) { try StateReader(root: root.url).status() }
    }
}

@Suite struct LogTailing {
    @Test func readsIncrementallyAndHandlesPartialLines() throws {
        let root = try TempRoot()
        try root.write("switch.log", "2026-12-15T14:14:04+08:00 started (tun)\n2026-12-15T14:20:00+08:00 github direct -> iphone (health)\n2026-12-15T14:2")
        var tail = LogTail(url: root.state.appendingPathComponent("switch.log"))
        let first = tail.refresh()
        #expect(first)
        #expect(tail.events.count == 2)
        let again = tail.refresh()
        #expect(!again)
        try root.append("switch.log", "1:00+08:00 controller stopped\n")
        let third = tail.refresh()
        #expect(third)
        #expect(tail.events.map(\.kind).last == .stopped)
        #expect(tail.events.count == 3)
    }

    @Test func restartsWhenTruncatedAndKeepsTail() throws {
        let root = try TempRoot()
        let lines = (0..<20).map { "2026-12-15T14:\(String(format: "%02d", $0)):00+08:00 github direct -> iphone (health)\n" }.joined()
        try root.write("switch.log", lines)
        var tail = LogTail(url: root.state.appendingPathComponent("switch.log"), keep: 5)
        tail.refresh()
        #expect(tail.events.count == 5)
        try root.write("switch.log", "2026-12-16T09:00:00+08:00 started (local)\n")
        tail.refresh()
        #expect(tail.events.map(\.kind) == [.started("local")])
    }

    @Test func recordedLogMatchesParser() throws {
        let root = try TempRoot()
        try root.write("switch.log", try fixture("log.txt"))
        var tail = LogTail(url: root.state.appendingPathComponent("switch.log"))
        tail.refresh()
        #expect(tail.events.map(\.message) == LogParser.parse(try fixture("log.txt")).map(\.message))
    }
}
